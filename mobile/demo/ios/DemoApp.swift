import Foundation
import UIKit
import Darwin

private func writeFileAtomic(_ content: String, to url: URL) {
  let tmp = url.appendingPathExtension("tmp")
  do {
    try content.write(to: tmp, atomically: false, encoding: .utf8)
    if rename(tmp.path, url.path) != 0 {
      try? FileManager.default.removeItem(at: url)
      _ = rename(tmp.path, url.path)
    }
  } catch {
    demo_host_log("DemoApp: writeFileAtomic failed for \(url.path): \(error)")
  }
}

private func appendLine(_ line: String, to url: URL) {
  guard let data = (line + "\n").data(using: .utf8) else { return }
  if FileManager.default.fileExists(atPath: url.path) {
    if let fh = try? FileHandle(forWritingTo: url) {
      fh.seekToEndOfFile()
      fh.write(data)
      try? fh.close()
    }
  } else {
    try? data.write(to: url)
  }
}

private final class DemoState {
  static let shared = DemoState()
  var lifecycleUrl: URL?
  weak var statusView: UITextView?

  func appendStatus(_ line: String) {
    DispatchQueue.main.async { [weak self] in
      guard let tv = self?.statusView else { return }
      tv.text = (tv.text ?? "") + line + "\n"
      let bottom = NSRange(location: max(0, tv.text.count - 1), length: 1)
      tv.scrollRangeToVisible(bottom)
    }
  }

  func recordLifecycle(_ event: String) {
    let msg = "LIFECYCLE: \(event) (pid=\(getpid()))"
    demo_host_log(msg)
    if let url = lifecycleUrl {
      appendLine(msg, to: url)
    }
    appendStatus(msg)
  }
}

final class DemoWorkerThread: Thread {
  private let ctlDir: URL

  init(ctlDir: URL) {
    self.ctlDir = ctlDir
    super.init()
    self.name = "co.logos.m27demo.worker"
    self.stackSize = 4 * 1024 * 1024
  }

  override func main() {
    let fm = FileManager.default
    let pid = getpid()

    guard let libraryDir = fm.urls(for: .libraryDirectory, in: .userDomainMask).first else {
      DemoState.shared.appendStatus("FATAL: no Library directory")
      _exit(2)
    }

    // 1. Create `<container>/Library/Application Support/lcn` with mode 0700 and set
    //    `URLResourceValues.isExcludedFromBackup = true` BEFORE starting the Runtime.
    var lcnDir = libraryDir
      .appendingPathComponent("Application Support", isDirectory: true)
      .appendingPathComponent("lcn", isDirectory: true)
    let logDir = libraryDir
      .appendingPathComponent("Caches", isDirectory: true)
      .appendingPathComponent("lcn-logs", isDirectory: true)

    do {
      try fm.createDirectory(
        at: lcnDir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      _ = chmod(lcnDir.path, 0o700)

      var rv = URLResourceValues()
      rv.isExcludedFromBackup = true
      try lcnDir.setResourceValues(rv)

      let verified = try lcnDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
      guard verified.isExcludedFromBackup == true else {
        DemoState.shared.appendStatus("FATAL: isExcludedFromBackup verification failed")
        _exit(3)
      }

      try fm.createDirectory(
        at: logDir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      try fm.createDirectory(
        at: ctlDir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
    } catch {
      DemoState.shared.appendStatus("FATAL: directory setup failed: \(error)")
      _exit(4)
    }

    // 2. Read `app-config.cbor` strictly from read-only `Bundle.main` (Fable 2026-12-05).
    guard let cfgUrl = Bundle.main.url(forResource: "app-config", withExtension: "cbor") else {
      DemoState.shared.appendStatus("FATAL: Bundle.main/app-config.cbor missing")
      _exit(5)
    }
    let bundlePath = Bundle.main.bundleURL.standardizedFileURL.path
    let cfgPath = cfgUrl.standardizedFileURL.path
    guard cfgPath.hasPrefix(bundlePath + "/") else {
      DemoState.shared.appendStatus("FATAL: app-config.cbor outside Bundle.main: \(cfgPath)")
      _exit(6)
    }
    let cfgData: Data
    do {
      cfgData = try Data(contentsOf: cfgUrl)
    } catch {
      DemoState.shared.appendStatus("FATAL: cannot read Bundle.main/app-config.cbor: \(error)")
      _exit(7)
    }
    guard !cfgData.isEmpty else {
      DemoState.shared.appendStatus("FATAL: Bundle.main/app-config.cbor is empty")
      _exit(8)
    }

    DemoState.shared.appendStatus("Starting Logos Runtime (config \(cfgData.count) bytes from Bundle.main)...")

    // 3. Start the single Runtime in this process via demo_host_start.
    let startRc: Int32 = cfgData.withUnsafeBytes { rawBuf in
      let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress
      return demo_host_start(ptr, cfgData.count, logDir.path)
    }

    demo_host_log("read-only bundle config: \(cfgPath) (\(cfgData.count) bytes, inside Bundle.main=\(bundlePath))")
    demo_host_log("iOS backup exclusion: path=\(lcnDir.path) mode=0700 isExcludedFromBackup=true")

    let startedUrl = ctlDir.appendingPathComponent("started.\(pid)")
    if startRc != 0 {
      DemoState.shared.appendStatus("demo_host_start FAILED (rc=\(startRc))")
      writeFileAtomic("FAIL \(pid) \(startRc)\n", to: startedUrl)
      demo_host_shutdown_and_exit(1)
    }

    DemoState.shared.appendStatus("All 5 instances running (pid=\(pid)). Waiting for commands...")
    writeFileAtomic("OK \(pid)\n", to: startedUrl)

    // 4. Command loop driven by run-demo-ios.sh through `<ctlDir>/cmd.<pid>.<seq>`.
    var seq = 1
    var outBuf = [CChar](repeating: 0, count: 8192)
    while true {
      let cmdUrl = ctlDir.appendingPathComponent("cmd.\(pid).\(seq)")
      if !fm.fileExists(atPath: cmdUrl.path) {
        usleep(50_000)
        continue
      }

      let rawCmd: String
      do {
        rawCmd = try String(contentsOf: cmdUrl, encoding: .utf8)
          .trimmingCharacters(in: .newlines)
      } catch {
        usleep(50_000)
        continue
      }

      let resUrl = ctlDir.appendingPathComponent("res.\(pid).\(seq)")
      DemoState.shared.appendStatus("cmd[\(seq)]: \(rawCmd)")

      if rawCmd.hasPrefix("step ") {
        let rest = String(rawCmd.dropFirst(5))
        let parts = rest.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        let label = parts.count > 0 ? String(parts[0]) : "step"
        let stepName = parts.count > 1 ? String(parts[1]) : ""
        let arg = parts.count > 2 ? String(parts[2]) : ""
        outBuf[0] = 0
        let rc = demo_host_step(label, stepName, arg, &outBuf, outBuf.count)
        let outStr = String(cString: outBuf)
        let prefix = (rc == 0) ? "PASS" : "FAIL"
        DemoState.shared.appendStatus("\(prefix) [\(stepName)]: \(outStr)")
        writeFileAtomic("\(prefix) \(outStr)\n", to: resUrl)
      } else if rawCmd == "openmetrics" {
        outBuf[0] = 0
        let rc = demo_host_check_openmetrics(&outBuf, outBuf.count)
        let outStr = String(cString: outBuf)
        let prefix = (rc == 0) ? "PASS" : "FAIL"
        DemoState.shared.appendStatus("\(prefix) [openmetrics]: \(outStr)")
        writeFileAtomic("\(prefix) \(outStr)\n", to: resUrl)
      } else if rawCmd.hasPrefix("snapshot ") {
        let label = String(rawCmd.dropFirst(9))
        let rc = demo_host_snapshot(label)
        let prefix = (rc == 0) ? "PASS" : "FAIL"
        DemoState.shared.appendStatus("\(prefix) [snapshot \(label)]")
        writeFileAtomic("\(prefix)\n", to: resUrl)
      } else if rawCmd.hasPrefix("log ") {
        let msg = String(rawCmd.dropFirst(4))
        demo_host_log(msg)
        writeFileAtomic("PASS\n", to: resUrl)
      } else if rawCmd.hasPrefix("shutdown ") {
        let codeStr = String(rawCmd.dropFirst(9)).trimmingCharacters(in: .whitespaces)
        let code = Int32(codeStr) ?? 0
        DemoState.shared.appendStatus("Clean shutdown (exit=\(code))...")
        writeFileAtomic("PASS exiting\n", to: resUrl)
        demo_host_shutdown_and_exit(code)
      } else {
        writeFileAtomic("FAIL unknown command: \(rawCmd)\n", to: resUrl)
      }

      seq += 1
    }
  }
}

@objc(SceneDelegate)
final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
  var window: UIWindow?

  func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    guard let windowScene = scene as? UIWindowScene else { return }
    let win = UIWindow(windowScene: windowScene)
    let vc = UIViewController()
    vc.view.backgroundColor = .systemBackground

    let tv = UITextView(frame: vc.view.bounds.insetBy(dx: 12, dy: 48))
    tv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    tv.isEditable = false
    tv.font = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    tv.text = "Logos Core M2.7 iOS Demo (pid=\(getpid()))\n"
    vc.view.addSubview(tv)

    win.rootViewController = vc
    win.makeKeyAndVisible()
    self.window = win
    DemoState.shared.statusView = tv
  }

  func sceneWillResignActive(_ scene: UIScene) {
    DemoState.shared.recordLifecycle("applicationWillResignActive")
  }

  func sceneDidEnterBackground(_ scene: UIScene) {
    DemoState.shared.recordLifecycle("applicationDidEnterBackground")
  }

  func sceneWillEnterForeground(_ scene: UIScene) {
    DemoState.shared.recordLifecycle("applicationWillEnterForeground")
  }

  func sceneDidBecomeActive(_ scene: UIScene) {
    DemoState.shared.recordLifecycle("applicationDidBecomeActive")
  }
}

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
  private var worker: DemoWorkerThread?

  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
  ) -> Bool {
    let fm = FileManager.default
    let libraryDir = fm.urls(for: .libraryDirectory, in: .userDomainMask).first!
    let ctlDir = libraryDir
      .appendingPathComponent("Caches", isDirectory: true)
      .appendingPathComponent("lcn-ctl", isDirectory: true)
    try? fm.createDirectory(
      at: ctlDir,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    DemoState.shared.lifecycleUrl = ctlDir.appendingPathComponent("lifecycle.\(getpid()).log")

    let w = DemoWorkerThread(ctlDir: ctlDir)
    self.worker = w
    w.start()
    return true
  }

  func application(
    _ application: UIApplication,
    configurationForConnecting connectingSceneSession: UISceneSession,
    options: UIScene.ConnectionOptions
  ) -> UISceneConfiguration {
    let cfg = UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
    cfg.delegateClass = SceneDelegate.self
    return cfg
  }
}
