## lcn-node: one-command 5-module Logos Core devnet launcher (L2).
##
##   lcn-node [run]   configure a data directory if it is new, start logosd with
##                    storage, lez_rln, rln, delivery, and blockchain, wait until
##                    all 5 are ready (and delivery reaches node_state "running"),
##                    and stay in the foreground until Ctrl+C, SIGTERM, or SIGHUP
##   lcn-node stop    the same stop, for a node whose launcher is gone
##   lcn-node ctl …   logosctl on the node's session
##   lcn-node reset   remove what lcn-node made in the data directory
##
## Shutdown uses W3-S orchestration preparations (`storage` stop/start and
## `delivery` stop/start configured in `daemon-config.cbor`), so `daemon stop --wait`
## and `SIGTERM` prepare both modules cleanly without a manual `storage.stop` CLI call.

import std/[json, monotimes, nativesockets, net, os, posix, strutils, times]
import results
import logos_core/durable
import logos_daemon/daemon_config_types
import ./nodelib

const
  Instances = [
    (StorageModule, StorageInstance),
    (LezRlnModule, LezRlnInstance),
    (RlnModule, RlnInstance),
    (DeliveryModule, DeliveryInstance),
    (BlockchainModule, BlockchainInstance),
  ]
  JsonMarker = "lcn-node.json"
  CreatingMarker = "lcn-node.creating"
  LockFile = "lcn-node.lock"
  OwnDirs = ["session", "config", "logs", "keygen"]
  JsonFormat = 2
  DefaultStartupTimeoutS = 300
  StatusTimeoutMs = 60_000
  # W3-S stop bounds: preparation phase (20 s) + shutdown grace (20 s) + margin.
  DaemonStopMs = PrepareGraceMs + ShutdownGraceMs + 5_000
  LogosdExitMs = PrepareGraceMs + 2 * ShutdownGraceMs + 5_000 + 10_000
  KillWaitMs = 5_000
  HostWaitMs = 10_000
  ModuleHostName = "logos-module-host"
  KeystoreTimeoutMs = 180_000
  KeptLogs = 3
  EndpointTail = len("/run/ep/") + 8 + len("/logos_.sock")

  FingerprintNames = [
    ("storage_library_blake3", "the storage library's BLAKE3-256"),
    ("lez_rln_library_blake3", "the lez_rln library's BLAKE3-256"),
    ("rln_library_blake3", "the rln library's BLAKE3-256"),
    ("delivery_library_blake3", "the delivery library's BLAKE3-256"),
    ("blockchain_library_blake3", "the blockchain library's BLAKE3-256"),
    ("storage_primary_root", "storage's primary contract root"),
    ("lcn_storage_fetch_root", "lcn.storage_fetch's root"),
    ("lez_rln_primary_root", "lez_rln's primary contract root"),
    ("rln_primary_root", "rln's primary contract root"),
    ("delivery_primary_root", "delivery's primary contract root"),
    ("blockchain_v2_root", "blockchain's v2 contract root"),
    ("blockchain_v1_root", "blockchain's v1 contract root"),
    ("storage_declaration_blake3", "storage's configuration declaration (BLAKE3-256)"),
    ("lez_rln_declaration_blake3", "lez_rln's configuration declaration (BLAKE3-256)"),
    ("rln_declaration_blake3", "rln's configuration declaration (BLAKE3-256)"),
    ("delivery_declaration_blake3", "delivery's configuration declaration (BLAKE3-256)"),
    ("blockchain_declaration_blake3", "blockchain's configuration declaration (BLAKE3-256)"),
    ("storage_entry_blake3", "the storage instance's module entry (BLAKE3-256)"),
    ("lez_rln_entry_blake3", "the lez_rln instance's module entry (BLAKE3-256)"),
    ("rln_entry_blake3", "the rln instance's module entry (BLAKE3-256)"),
    ("delivery_entry_blake3", "the delivery instance's module entry (BLAKE3-256)"),
    ("blockchain_entry_blake3", "the blockchain instance's module entry (BLAKE3-256)"),
    ("permissions_blake3", "the permissions section (BLAKE3-256)"),
  ]
  EntryNames = [
    "storage_entry_blake3",
    "lez_rln_entry_blake3",
    "rln_entry_blake3",
    "delivery_entry_blake3",
    "blockchain_entry_blake3",
  ]
  PathNames = [
    ("module_host", "the Module Host"),
    ("storage_library", "the storage library"),
    ("lez_rln_library", "the lez_rln library"),
    ("rln_library", "the rln library"),
    ("delivery_library", "the delivery library"),
    ("blockchain_library", "the blockchain library"),
    ("blockchain_deployment", "blockchain's deployment file"),
  ]
  Usage =
    """usage: lcn-node [--data-dir DIR] [run] [--startup-timeout SECONDS]
                [--blockchain-port PORT] [--blend-port PORT]
       lcn-node [--data-dir DIR] stop
       lcn-node [--data-dir DIR] ctl LOGOSCTL-ARGS...
       lcn-node [--data-dir DIR] reset [--yes]

run (the default): the first run in a new or empty data directory configures a
  local 5-module offline devnet node (storage, lez_rln, rln, delivery, and
  blockchain); every run starts logosd, waits until all 5 are ready (and
  delivery reaches node_state "running", --startup-timeout default 300 s), and
  stays in the foreground. Ctrl+C, SIGTERM, or SIGHUP runs `daemon stop --wait`
  (with W3-S preparations for storage and delivery). A second Ctrl+C sends
  logosd SIGTERM, a third SIGKILL.
  --blockchain-port and --blend-port fix blockchain's two loopback ports at the
  first run; they are free ones otherwise, and kept.
stop: the same stop, for a node whose launcher is gone.
ctl: logosctl --session-dir <data>/session LOGOSCTL-ARGS...
reset: removes what lcn-node made in the data directory (the devnet's chain and
  all module state with it), after you type "reset" (--yes: without asking).

One data directory, one build: a directory made by another build of the
libraries, contracts or configuration declarations is refused; run the build
that made it, or reset it.

The data directory: --data-dir, else LCN_NODE_DATA_DIR, else
$XDG_DATA_HOME/lcn-node, else ~/.local/share/lcn-node."""

# Output -------------------------------------------------------------------------------

proc say(text: string) =
  try:
    stdout.writeLine(text)
    stdout.flushFile()
  except IOError:
    discard

proc warn(text: string) =
  try:
    stderr.writeLine("lcn-node: " & text)
  except IOError:
    discard

proc toStr(b: openArray[byte]): string =
  result = newString(b.len)
  if b.len > 0:
    copyMem(addr result[0], unsafeAddr b[0], b.len)

proc ms(d: Duration): int64 =
  d.inMilliseconds

proc elapsed(t0: MonoTime): string =
  $((getMonoTime() - t0).inSeconds) & " s"

proc secs(t0: MonoTime): string =
  formatFloat(float((getMonoTime() - t0).ms) / 1000.0, ffDecimal, 1) & " s"

# Signals ------------------------------------------------------------------------------

var
  signalCount {.volatile.}: cint
  firstSignal {.volatile.}: cint
  hangups {.volatile.}: cint

proc onSignal(sig: cint) {.noconv.} =
  if signalCount == 0:
    firstSignal = sig
  signalCount = signalCount + 1

proc onHangup(sig: cint) {.noconv.} =
  hangups = hangups + 1
  if signalCount == 0:
    firstSignal = sig
    signalCount = 1

proc installSignals() =
  var sa: Sigaction
  sa.sa_handler = onSignal
  discard sigemptyset(sa.sa_mask)
  sa.sa_flags = 0
  for s in [SIGINT, SIGTERM]:
    discard sigaction(s, sa, nil)
  var hup: Sigaction
  hup.sa_handler = onHangup
  discard sigemptyset(hup.sa_mask)
  hup.sa_flags = 0
  discard sigaction(SIGHUP, hup, nil)
  var ign: Sigaction
  ign.sa_handler = SIG_IGN
  discard sigemptyset(ign.sa_mask)
  discard sigaction(SIGPIPE, ign, nil)

proc signals(): int =
  int(signalCount)

proc signalName(sig: cint): string =
  if sig == SIGINT: "SIGINT"
  elif sig == SIGTERM: "SIGTERM"
  elif sig == SIGHUP: "SIGHUP"
  elif sig == SIGKILL: "SIGKILL"
  else: "signal " & $sig

proc interruptedStatus(): int =
  128 + int(firstSignal)

proc cExit(code: cint) {.importc: "exit", header: "<stdlib.h>", noreturn.}

proc finish(code: int) {.noreturn.} =
  try:
    stdout.flushFile()
    stderr.flushFile()
  except IOError:
    discard
  cExit(cint(code))

# Children: each in its own process group, stdin from /dev/null ------------------------

type
  Spawned = object
    pid: Pid
    outFd, errFd: cint

  Outcome = object
    code: int
    output, errors: string
    aborted: bool
    timedOut: bool

proc exitCodeOf(status: cint): int =
  if WIFEXITED(status):
    int(WEXITSTATUS(status))
  elif WIFSIGNALED(status):
    128 + int(WTERMSIG(status))
  else:
    1

proc describeStatus(status: cint): string =
  if WIFEXITED(status):
    "exited with status " & $WEXITSTATUS(status)
  elif WIFSIGNALED(status):
    "was ended by " & signalName(WTERMSIG(status))
  else:
    "ended (wait status " & $status & ")"

proc spawnChild(
    argv: seq[string],
    outPath = "",
    errPath = "",
    env: openArray[(string, string)] = [],
): Spawned =
  var fa: Tposix_spawn_file_actions
  var attr: Tposix_spawnattr
  discard posix_spawn_file_actions_init(fa)
  discard posix_spawnattr_init(attr)
  discard posix_spawn_file_actions_addopen(fa, 0, "/dev/null", O_RDONLY, Mode(0))
  var pipes: array[2, array[2, cint]]
  result.outFd = -1
  result.errFd = -1
  for i, path in [outPath, errPath]:
    let target = cint(i + 1)
    if path.len == 0:
      if pipe(pipes[i]) != 0:
        die("cannot make a pipe: " & $strerror(errno))
      for fd in pipes[i]:
        discard fcntl(fd, F_SETFD, FD_CLOEXEC)
      discard posix_spawn_file_actions_adddup2(fa, pipes[i][1], target)
    else:
      discard posix_spawn_file_actions_addopen(
        fa, target, cstring(path), O_WRONLY or O_CREAT or O_APPEND, Mode(0o600)
      )
  discard posix_spawnattr_setpgroup(attr, 0)
  var mask, defaults: Sigset
  discard sigemptyset(mask)
  discard sigemptyset(defaults)
  for s in [SIGINT, SIGTERM, SIGHUP, SIGPIPE, SIGQUIT]:
    discard sigaddset(defaults, s)
  discard posix_spawnattr_setsigmask(attr, mask)
  discard posix_spawnattr_setsigdefault(attr, defaults)
  discard posix_spawnattr_setflags(
    attr, POSIX_SPAWN_SETPGROUP or POSIX_SPAWN_SETSIGMASK or POSIX_SPAWN_SETSIGDEF
  )
  var envList: seq[string]
  for k, v in envPairs():
    var replaced = false
    for (ek, _) in env:
      if ek == k:
        replaced = true
    if not replaced:
      envList.add(k & "=" & v)
  for (k, v) in env:
    envList.add(k & "=" & v)
  let cargv = allocCStringArray(argv)
  let cenv = allocCStringArray(envList)
  var pid: Pid
  let rc = posix_spawn(pid, cstring(argv[0]), fa, attr, cargv, cenv)
  deallocCStringArray(cargv)
  deallocCStringArray(cenv)
  discard posix_spawn_file_actions_destroy(fa)
  discard posix_spawnattr_destroy(attr)
  for i, path in [outPath, errPath]:
    if path.len == 0:
      discard posix.close(pipes[i][1])
  if rc != 0:
    for i, path in [outPath, errPath]:
      if path.len == 0:
        discard posix.close(pipes[i][0])
    die("cannot start " & argv[0] & ": " & $strerror(rc))
  result.pid = pid
  if outPath.len == 0:
    result.outFd = pipes[0][0]
  if errPath.len == 0:
    result.errFd = pipes[1][0]

proc await(s: Spawned, timeoutMs: int, abortAt = 0): Outcome =
  var fds = [s.outFd, s.errFd]
  var bufs: array[2, string]
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  var termSent, killSent, exited = false
  var termAt, drainUntil: MonoTime
  var status: cint
  var buf = newString(65536)
  while true:
    var pfds: seq[TPollfd]
    for fd in fds:
      if fd >= 0:
        pfds.add(TPollfd(fd: fd, events: POLLIN))
    if pfds.len > 0:
      if poll(addr pfds[0], Tnfds(pfds.len), 100) > 0:
        for p in pfds:
          if p.revents != 0:
            let i = (if p.fd == fds[0]: 0 else: 1)
            let r = posix.read(p.fd, addr buf[0], buf.len)
            if r > 0:
              bufs[i].add(buf[0 ..< r])
            elif r == 0 or (errno != EINTR and errno != EAGAIN):
              discard posix.close(p.fd)
              fds[i] = -1
    else:
      os.sleep(50)
    if not exited:
      let w = waitpid(s.pid, status, WNOHANG)
      if w == s.pid or (w < 0 and errno == ECHILD):
        exited = true
        drainUntil = getMonoTime() + initDuration(milliseconds = 500)
    if exited:
      if (fds[0] < 0 and fds[1] < 0) or getMonoTime() > drainUntil:
        break
      continue
    let now = getMonoTime()
    if not termSent:
      if abortAt > 0 and signals() >= abortAt:
        result.aborted = true
      elif now > deadline:
        result.timedOut = true
      if result.aborted or result.timedOut:
        discard kill(-s.pid, SIGTERM)
        termSent = true
        termAt = now
    elif not killSent and (now - termAt).ms > 2000:
      discard kill(-s.pid, SIGKILL)
      killSent = true
  for fd in fds:
    if fd >= 0:
      discard posix.close(fd)
  result.output = bufs[0]
  result.errors = bufs[1]
  result.code = exitCodeOf(status)

proc why(o: Outcome): string =
  if o.timedOut:
    return "no answer in time"
  if o.aborted:
    return "interrupted"
  try:
    let j = parseJson(o.output)
    for key in ["message", "error"]:
      if j.hasKey(key) and j[key].kind == JString:
        return j[key].getStr
  except CatchableError:
    discard
  var text = (o.errors.strip & "\n" & o.output.strip).strip
  if text.len > 600:
    text = "…" & text[^600 ..^ 1]
  if text.len == 0: "exit status " & $o.code else: text

proc text(j: JsonNode): string =
  if j.isNil: "" else: $j

proc reply(o: Outcome): JsonNode =
  try:
    parseJson(o.output)
  except CatchableError:
    newJNull()

# Build & Node -------------------------------------------------------------------------

type
  Build = object
    logosd, logosctl, keygen: string
    paths: NodePaths
    blockchainStandaloneCfg: string

  Opts = object
    dataDir: string
    startupTimeoutS: int
    port, blendPort: int
    yes: bool
    cmd: string
    rest: seq[string]
    given: seq[string]

  Node = object
    dir, session: string
    dirArg: string
    build: Build

  Logosd = object
    pid: Pid
    own: bool
    ended: bool
    status: cint
    probedAt: MonoTime

var previousLogosd = ""

proc envPath(name: string, dir = false): string =
  result = getEnv(name)
  if result.len == 0:
    die(name & " is not set: run lcn-node from its package (its bin/lcn-node sets it)")
  if not (if dir: dirExists(result) else: fileExists(result)):
    die(name & ": " & result & " does not exist")

proc buildFromEnv(): Build =
  Build(
    logosd: envPath("LCN_NODE_LOGOSD"),
    logosctl: envPath("LCN_NODE_LOGOSCTL"),
    keygen: envPath("LCN_NODE_KEYGEN"),
    paths: NodePaths(
      moduleHost: envPath("LCN_NODE_MODULE_HOST"),
      storagePackage: envPath("LCN_NODE_STORAGE_MODULE", dir = true),
      lezRlnPackage: envPath("LCN_NODE_LEZ_RLN_MODULE", dir = true),
      rlnPackage: envPath("LCN_NODE_RLN_MODULE", dir = true),
      deliveryPackage: envPath("LCN_NODE_DELIVERY_MODULE", dir = true),
      blockchainPackage: envPath("LCN_NODE_BLOCKCHAIN_MODULE", dir = true),
      blockchainDeployment: envPath("LCN_NODE_BLOCKCHAIN_DEPLOYMENT"),
      storageFetchCddl: envPath("LCN_NODE_STORAGE_FETCH_CDDL"),
    ),
    blockchainStandaloneCfg: envPath("LCN_NODE_BLOCKCHAIN_STANDALONE_CFG"),
  )

proc defaultDataDir(): string =
  let xdg = getEnv("XDG_DATA_HOME")
  if xdg.len > 0 and xdg.isAbsolute:
    return xdg / "lcn-node"
  let home = getEnv("HOME")
  if home.len == 0:
    die("no data directory: set --data-dir, LCN_NODE_DATA_DIR or HOME")
  home / ".local" / "share" / "lcn-node"

proc normal(path: string): string =
  try:
    absolutePath(path).normalizedPath
  except CatchableError as e:
    die(path & " cannot be resolved: " & e.msg)

proc resolveNode(o: Opts, needBuild = true): Node =
  var d = o.dataDir
  if d.len == 0:
    d = getEnv("LCN_NODE_DATA_DIR")
  let explicit = d.len > 0
  if d.len == 0:
    d = defaultDataDir()
  result.dir = normal(d)
  result.session = normal(result.dir / "session")
  if explicit and result.dir != normal(defaultDataDir()):
    result.dirArg = " --data-dir " & quoteShell(result.dir)
  if needBuild:
    result.build = buildFromEnv()

proc ctl(
    n: Node,
    args: openArray[string],
    timeoutMs: int,
    abortAt = 0,
    mode = "--json",
    limitMs = 0,
): Outcome =
  var argv = @[n.build.logosctl, "--session-dir", n.session]
  if mode.len > 0:
    argv.add(mode)
  argv.add(["--timeout", $timeoutMs])
  argv.add(args)
  await(spawnChild(argv), (if limitMs > 0: limitMs else: timeoutMs + 2000), abortAt)

# Session path length [DAEMON.md §2; G58] ----------------------------------------------

{.emit: """/*TYPESECTION*/
#include <sys/un.h>
static int lcnNodeSunPathBytes(void) {
  return (int)sizeof(((struct sockaddr_un *)0)->sun_path);
}
""".}

proc lcnNodeSunPathBytes(): cint {.importc, nodecl.}

proc checkSessionPath(n: Node) =
  let limit = int(lcnNodeSunPathBytes()) - 1 - EndpointTail
  if n.session.len > limit:
    die(
      "the session path " & n.session & " is " & $n.session.len & " bytes; logosd allows " &
        "at most " & $limit & " here, so that its endpoints fit a unix socket address " &
        "(DAEMON.md §2). Name a shorter --data-dir."
    )

# Machine checks [G116; F9] ------------------------------------------------------------

proc checkAdx() =
  when defined(linux) and defined(amd64):
    var flags: seq[string]
    try:
      for line in lines("/proc/cpuinfo"):
        if line.startsWith("flags"):
          flags = line.splitWhitespace
          break
    except CatchableError as e:
      die("/proc/cpuinfo cannot be read: " & e.msg)
    if "adx" notin flags:
      die(
        "this CPU has no ADX, which the blockchain node needs on x86_64 (G116); " &
          "it would end with SIGILL"
      )

proc portTaken(port: uint16): bool =
  for (typ, proto) in [
    (SockType.SOCK_DGRAM, Protocol.IPPROTO_UDP),
    (SockType.SOCK_STREAM, Protocol.IPPROTO_TCP),
  ]:
    var s: Socket
    try:
      s = newSocket(Domain.AF_INET, typ, proto)
    except CatchableError:
      return true
    try:
      s.bindAddr(Port(port), LoopbackHost)
    except CatchableError:
      s.close()
      return true
    s.close()
  false

proc checkPorts(port, blendPort: uint16) =
  for (name, p) in [("swarm", port), ("blend", blendPort)]:
    if portTaken(p):
      die(
        "blockchain's " & name & " port " & $p & " on 127.0.0.1 is taken; this data " &
          "directory keeps it (a first-run choice). Free it, or reset the directory."
      )

# Locks --------------------------------------------------------------------------------

var
  LOCK_EX {.importc, header: "<sys/file.h>".}: cint
  LOCK_NB {.importc, header: "<sys/file.h>".}: cint

proc flock(fd: cint, op: cint): cint {.importc, header: "<sys/file.h>".}

proc lockLauncher(dir: string): Result[cint, string] =
  let path = dir / LockFile
  for attempt in 0 .. 2:
    let fd = posix.open(cstring(path), O_RDWR or O_CREAT or O_CLOEXEC, Mode(0o600))
    if fd < 0:
      return err("cannot open " & path & ": " & $strerror(errno))
    if flock(fd, LOCK_EX or LOCK_NB) != 0:
      let e = errno
      discard posix.close(fd)
      if e == EWOULDBLOCK or e == EAGAIN:
        var pid = ""
        try:
          pid = readFile(path).strip
        except CatchableError:
          discard
        return err(
          "another lcn-node" & (if pid.len > 0: " (pid " & pid & ")" else: "") & " runs on " &
            dir
        )
      return err("cannot lock " & path & ": " & $strerror(e))
    var held, there: Stat
    if fstat(fd, held) == 0 and stat(cstring(path), there) == 0 and
        held.st_dev == there.st_dev and held.st_ino == there.st_ino:
      discard ftruncate(fd, 0)
      let me = $getpid() & "\n"
      discard posix.write(fd, cstring(me), me.len)
      return ok(fd)
    discard posix.close(fd)
  err(path & " was replaced while lcn-node locked it; run it again")

proc sessionHeld(session: string): bool =
  if not dirExists(session):
    return false
  var l = acquire(session)
  if l.isErr:
    if "in use" in l.error:
      return true
    die("the session " & session & " cannot be checked: " & l.error)
  var held = l.get
  release(held)
  false

# Data directory -----------------------------------------------------------------------

type DirState = enum
  dsMissing
  dsEmpty
  dsLater
  dsUnfinished
  dsForeign

proc classify(dir: string): DirState =
  if not dirExists(dir):
    if fileExists(dir) or symlinkExists(dir):
      return dsForeign
    return dsMissing
  if fileExists(dir / JsonMarker):
    return dsLater
  if fileExists(dir / CreatingMarker):
    return dsUnfinished
  try:
    for kind, p in walkDir(dir, relative = true):
      if p != LockFile:
        return dsForeign
  except CatchableError as e:
    die(dir & " cannot be read: " & e.msg)
  dsEmpty

proc privateDir(path: string) =
  if not dirExists(path):
    if mkdir(cstring(path), Mode(0o700)) != 0 and errno != EEXIST:
      die("cannot make " & path & ": " & $strerror(errno))
  discard chmod(cstring(path), Mode(0o700))

proc removeEntries(dir: string, lockToo: bool) =
  for d in OwnDirs:
    if dirExists(dir / d) or symlinkExists(dir / d):
      try:
        if symlinkExists(dir / d): removeFile(dir / d) else: removeDir(dir / d)
      except CatchableError as e:
        die("cannot remove " & dir / d & ": " & e.msg)
  var files = @[JsonMarker, JsonMarker & ".tmp", CreatingMarker]
  if lockToo:
    files.add(LockFile)
  for f in files:
    try:
      removeFile(dir / f)
    except CatchableError as e:
      die("cannot remove " & dir / f & ": " & e.msg)

proc writeAtomically(path, text: string) =
  try:
    writeFile(path & ".tmp", text)
    moveFile(path & ".tmp", path)
  except CatchableError as e:
    die("cannot write " & path & ": " & e.msg)

# Fingerprint & marker -----------------------------------------------------------------

proc fingerprint(c: NodeConfig): JsonNode =
  %*{
    "storage_library_blake3": hexOf(c.storageHash),
    "lez_rln_library_blake3": hexOf(c.lezRlnHash),
    "rln_library_blake3": hexOf(c.rlnHash),
    "delivery_library_blake3": hexOf(c.deliveryHash),
    "blockchain_library_blake3": hexOf(c.blockchainHash),
    "storage_primary_root": hexOf(c.storagePrimary),
    "lcn_storage_fetch_root": hexOf(c.storageFetch),
    "lez_rln_primary_root": hexOf(c.lezRlnPrimary),
    "rln_primary_root": hexOf(c.rlnPrimary),
    "delivery_primary_root": hexOf(c.deliveryPrimary),
    "blockchain_v2_root": hexOf(c.blockchainV2),
    "blockchain_v1_root": hexOf(c.blockchainV1),
    "storage_declaration_blake3": blake3Hex(c.storageDecl),
    "lez_rln_declaration_blake3": blake3Hex(c.lezRlnDecl),
    "rln_declaration_blake3": blake3Hex(c.rlnDecl),
    "delivery_declaration_blake3": blake3Hex(c.deliveryDecl),
    "blockchain_declaration_blake3": blake3Hex(c.blockchainDecl),
    "storage_entry_blake3": blake3Hex(c.storageEntry),
    "lez_rln_entry_blake3": blake3Hex(c.lezRlnEntry),
    "rln_entry_blake3": blake3Hex(c.rlnEntry),
    "delivery_entry_blake3": blake3Hex(c.deliveryEntry),
    "blockchain_entry_blake3": blake3Hex(c.blockchainEntry),
    "permissions_blake3": blake3Hex(c.permissions),
  }

proc pathsOf(c: NodeConfig, b: Build): JsonNode =
  %*{
    "module_host": c.moduleHost,
    "storage_library": c.storageLib,
    "lez_rln_library": c.lezRlnLib,
    "rln_library": c.rlnLib,
    "delivery_library": c.deliveryLib,
    "blockchain_library": c.blockchainLib,
    "blockchain_deployment": c.deployment,
    "logosd": b.logosd,
  }

proc markerOf(c: NodeConfig, b: Build, setHash: string): JsonNode =
  %*{
    "format": JsonFormat,
    "program": "lcn-node",
    "fingerprint": fingerprint(c),
    "choices": {"blockchain_port": int(c.port), "blend_port": int(c.blendPort)},
    "paths": pathsOf(c, b),
    "configuration_blake3": setHash,
  }

proc readMarker(dir: string): JsonNode =
  let path = dir / JsonMarker
  try:
    result = parseJson(readFile(path))
  except CatchableError as e:
    die(path & " cannot be read: " & e.msg & ". Reset the directory (lcn-node reset).")
  if result{"format"}.getInt != JsonFormat or result{"fingerprint"}.isNil or
      result{"fingerprint"}.kind != JObject or result{"choices"}.isNil or
      result{"choices"}.kind != JObject:
    die(path & " is not a format " & $JsonFormat & " marker. Reset the directory.")

proc configOf(n: Node, port, blendPort: uint16): NodeConfig =
  nodeConfig(n.build.paths, port, blendPort)

proc printConfig(c: NodeConfig) =
  say("  storage library BLAKE3       " & hexOf(c.storageHash))
  say("  lez_rln library BLAKE3       " & hexOf(c.lezRlnHash))
  say("  rln library BLAKE3           " & hexOf(c.rlnHash))
  say("  delivery library BLAKE3      " & hexOf(c.deliveryHash))
  say("  blockchain library BLAKE3    " & hexOf(c.blockchainHash))
  say("  blockchain swarm/blend ports " & $c.port & " / " & $c.blendPort & " on 127.0.0.1")

proc interruptedBeforeStart() {.noreturn.} =
  say("lcn-node: " & signalName(firstSignal) & ": stopped before logosd started")
  finish(interruptedStatus())

proc heldConfig(n: Node, abortAt = 1): string =
  let current = n.dir / "config" / "current.cbor"
  try:
    removeFile(current)
  except CatchableError:
    discard
  let g = n.ctl(
    ["daemon", "config", "get", "--format", "cbor", "--out", current], 30_000,
    abortAt = abortAt,
  )
  if g.aborted:
    interruptedBeforeStart()
  if g.code != 0:
    die("logosctl daemon config get: " & why(g))
  try:
    result = readFile(current)
    removeFile(current)
  except CatchableError as e:
    die("cannot read " & current & ": " & e.msg)

proc writeDiag(n: Node, abortAt = 0) =
  let diag = n.dir / "config" / "daemon-config.diag"
  try:
    removeFile(diag)
  except CatchableError:
    discard
  let d = n.ctl(
    ["daemon", "config", "get", "--format", "diag", "--out", diag],
    30_000,
    abortAt = abortAt,
  )
  if d.code != 0 and not d.aborted:
    warn("the readable copy config/daemon-config.diag was not written: " & why(d))

proc firstRun(n: Node, o: Opts): NodeConfig =
  let creating = n.dir / CreatingMarker
  writeAtomically(creating, "lcn-node first run, pid " & $getpid() & ", " & $now() & "\n")
  privateDir(n.dir / "config")
  privateDir(n.dir / "logs")
  let port = (if o.port > 0: uint16(o.port) else: freePort())
  var blendPort = (if o.blendPort > 0: uint16(o.blendPort) else: freePort())
  while blendPort == port:
    blendPort = freePort()
  if o.port > 0 or o.blendPort > 0:
    checkPorts(port, blendPort)
  say("lcn-node: the first run in " & n.dir)

  # The blockchain devnet keystore, generated by `lcn-keygen` in a child process [F6].
  let keygen = n.dir / "keygen"
  if dirExists(keygen):
    removeDir(keygen)
  privateDir(keygen)
  let bcLib =
    n.build.paths.blockchainPackage / "lib" / (DynlibFormat % "logos_blockchain_module")
  let bcCfgCddl =
    n.build.paths.blockchainPackage / "share" / "logos-blockchain-module" /
    "blockchain_config.cddl"
  say("--- the devnet keystore: a blockchain node's first start in keygen/ (logs/keystore.log)")
  let k = await(
    spawnChild(
      @[
        n.build.keygen,
        "--lib=" & bcLib,
        "--config-cddl=" & bcCfgCddl,
        "--deployment=" & n.build.paths.blockchainDeployment,
        "--standalone-config=" & n.build.blockchainStandaloneCfg,
        "--scratch=" & keygen / "scratch",
        "--out=" & keygen / "keystore.yaml",
      ],
      outPath = n.dir / "logs" / "keystore.log",
      errPath = n.dir / "logs" / "keystore.log",
    ),
    KeystoreTimeoutMs,
    abortAt = 1,
  )
  if k.aborted:
    interruptedBeforeStart()
  if k.code != 0 or k.timedOut or not fileExists(keygen / "keystore.yaml"):
    die("the keystore step failed (" & why(k) & "); its log: " & n.dir / "logs" / "keystore.log")
  removeDir(keygen / "scratch")

  # Daemon configuration.
  result = configOf(n, port, blendPort)
  let cfg = n.dir / "config" / "daemon-config.cbor"
  writeAtomically(cfg, toStr(result.bytes))
  say("--- the daemon configuration: config/daemon-config.cbor (" & $result.bytes.len & " bytes)")
  printConfig(result)
  if signals() > 0:
    interruptedBeforeStart()

  # Session initialization.
  say("--- logosctl init: " & n.session)
  let i = n.ctl(["init", "--config", "@" & cfg], 60_000, abortAt = 1)
  if i.aborted:
    interruptedBeforeStart()
  if i.code != 0:
    die("logosctl init: " & why(i))
  if signals() > 0:
    interruptedBeforeStart()

  # Install keystore (0600) in blockchain instance state before first start.
  let state = n.session / "state"
  for d in [state, state / "modules", state / "modules" / BlockchainInstance]:
    privateDir(d)
  let installed = state / "modules" / BlockchainInstance / "keystore.yaml"
  try:
    copyFile(keygen / "keystore.yaml", installed & ".tmp")
    setFilePermissions(installed & ".tmp", {fpUserRead, fpUserWrite})
    moveFile(installed & ".tmp", installed)
  except CatchableError as e:
    die("cannot install the keystore: " & e.msg)
  removeDir(keygen)
  say("--- the keystore installed (0600): session/state/modules/blockchain/keystore.yaml")

  let held = n.heldConfig()
  n.writeDiag(abortAt = 1)
  writeAtomically(
    n.dir / JsonMarker,
    pretty(markerOf(result, n.build, blake3Hex(held.toOpenArrayByte(0, held.high)))) & "\n",
  )
  try:
    removeFile(creating)
  except CatchableError as e:
    die("cannot remove " & creating & ": " & e.msg)
  say("--- the first run is done: " & JsonMarker & " written")

proc laterRun(n: Node, checked: NodeConfig): NodeConfig =
  var c = checked
  var m = readMarker(n.dir)
  say("lcn-node: " & n.dir & " (made by this build)")
  let kept = m{"paths"}
  let before = kept{"logosd"}.getStr
  if before.len > 0 and before != n.build.logosd:
    previousLogosd = before

  let held = n.heldConfig()
  let heldHash = blake3Hex(held.toOpenArrayByte(0, held.high))
  let heldConfig = decode(LcnDaemonConfig, held.toOpenArrayByte(0, held.high)).valueOr:
    die("the session's configuration does not decode: " & error)
  var dc = decode(LcnDaemonConfig, c.bytes).valueOr:
    die("this build's configuration does not decode: " & error)
  dc.runtime.runtime_instance_id = heldConfig.runtime.runtime_instance_id
  c.bytes = encode(dc).valueOr:
    die("the configuration does not encode")
  let paths = pathsOf(c, n.build)
  let recorded = m{"configuration_blake3"}.getStr

  if toStr(c.bytes) == held:
    if recorded != heldHash or kept.isNil or kept != paths:
      m["configuration_blake3"] = %heldHash
      m["paths"] = paths
      writeAtomically(n.dir / JsonMarker, pretty(m) & "\n")
    return c

  say("--- the configuration logosd holds differs from this build's; it is set again:")
  if recorded != heldHash:
    let name = "replaced-configuration-" & now().format("yyyyMMdd'-'HHmmss") & ".cbor"
    let path = n.dir / "logs" / name
    try:
      writeFile(path, held)
      setFilePermissions(path, {fpUserRead, fpUserWrite})
    except CatchableError as e:
      die("cannot keep the replaced configuration in " & path & ": " & e.msg)
    say(
      "  it was changed by hand (it is not the one lcn-node set last): it is replaced, " &
        "and kept in logs/" & name
    )
  proc heldPath(key: string): string =
    case key
    of "module_host":
      return heldConfig.runtime.module_host.get("")
    of "storage_library", "lez_rln_library", "rln_library", "delivery_library",
        "blockchain_library":
      let inst =
        case key
        of "storage_library": StorageInstance
        of "lez_rln_library": LezRlnInstance
        of "rln_library": RlnInstance
        of "delivery_library": DeliveryInstance
        else: BlockchainInstance
      for mm in heldConfig.modules.get(@[]):
        if mm.instance == inst and
            mm.implementation.kind == LcnAppImplementationKind.Process_hosted_dynamic:
          return mm.implementation.arm_Process_hosted_dynamic.artifact.local_path
      return ""
    else:
      return kept{key}.getStr
  var changed = 0
  for (key, label) in PathNames:
    let was = heldPath(key)
    if was != paths[key].getStr:
      say("  " & label & ": " & was & " -> " & paths[key].getStr)
      inc changed
  if changed == 0:
    say(
      "  no path differs: values logosd takes at each start do (grants, deadlines, " &
        "provisioned values)"
    )
  let cfg = n.dir / "config" / "daemon-config.cbor"
  writeAtomically(cfg, toStr(c.bytes))
  let s = n.ctl(["daemon", "config", "set", "@" & cfg], 60_000, abortAt = 1)
  if s.aborted:
    interruptedBeforeStart()
  if s.code != 0:
    die("logosctl daemon config set: " & why(s))
  let setBytes = n.heldConfig()
  n.writeDiag()
  m["configuration_blake3"] = %blake3Hex(setBytes.toOpenArrayByte(0, setBytes.high))
  m["paths"] = paths
  writeAtomically(n.dir / JsonMarker, pretty(m) & "\n")
  say("--- set; it applies at this start")
  c

# logosd -------------------------------------------------------------------------------

proc rotateLogs(logs: string) =
  for name in ["logosd.out", "logosd.err"]:
    let base = logs / name
    try:
      removeFile(base & "." & $KeptLogs)
      for i in countdown(KeptLogs - 1, 1):
        if fileExists(base & "." & $i):
          moveFile(base & "." & $i, base & "." & $(i + 1))
      if fileExists(base):
        moveFile(base, base & ".1")
    except CatchableError as e:
      warn("the logs were not rotated: " & e.msg)

proc logTail(n: Node, lines = 20): string =
  try:
    let all = readFile(n.dir / "logs" / "logosd.err").strip.splitLines
    all[max(0, all.len - lines) .. ^1].join("\n")
  except CatchableError:
    ""

proc commandOf(pid: int): string =
  when defined(linux):
    try:
      readFile("/proc/" & $pid & "/cmdline").replace('\0', ' ').strip
    except CatchableError:
      ""
  else:
    await(spawnChild(@["/bin/ps", "-ww", "-o", "command=", "-p", $pid]), 10_000).output.strip

proc hostsOf(pid: Pid): seq[(int, string)] =
  if pid <= 0:
    return
  let line = ModuleHostName & " --parent=" & $pid
  when defined(linux):
    try:
      for kind, p in walkDir("/proc", relative = true):
        if p.len == 0 or not p.allCharsInSet(Digits):
          continue
        var cmd = ""
        try:
          cmd = readFile("/proc" / p / "cmdline")
        except CatchableError:
          continue
        if cmd.strip(leading = false, chars = {'\0'}).replace('\0', ' ') == line:
          result.add((parseInt(p), line))
    except CatchableError:
      discard
  else:
    let o = await(spawnChild(@["/bin/ps", "-axww", "-o", "pid=,command="]), 10_000)
    for l in o.output.splitLines:
      let t = l.strip
      let sp = t.find(' ')
      if sp > 0 and t[sp + 1 .. ^1].strip == line:
        try:
          result.add((parseInt(t[0 ..< sp]), line))
        except ValueError:
          discard

proc checkEnded(lg: var Logosd, n: Node): bool =
  if lg.ended:
    return true
  if lg.own:
    var st: cint
    let w = waitpid(lg.pid, st, WNOHANG)
    if w == lg.pid:
      lg.ended = true
      lg.status = st
    elif w < 0 and errno == ECHILD:
      lg.ended = true
  elif lg.pid > 0:
    if kill(lg.pid, 0) != 0 and errno == ESRCH:
      lg.ended = true
  elif (getMonoTime() - lg.probedAt).ms >= 1000:
    lg.probedAt = getMonoTime()
    if not sessionHeld(n.session):
      lg.ended = true
  lg.ended

proc startLogosd(n: Node): Logosd =
  let logs = n.dir / "logs"
  privateDir(logs)
  rotateLogs(logs)
  let s = spawnChild(
    @[n.build.logosd, "--session-dir", n.session, "--log-level", "info"],
    outPath = logs / "logosd.out",
    errPath = logs / "logosd.err",
  )
  try:
    writeFile(logs / "logosd.pid", $s.pid & "\n")
  except CatchableError:
    discard
  Logosd(pid: s.pid, own: true)

# Stop (W3-S: logosd orchestrator runs storage & delivery preparations) ----------------

type Stop = object
  base: int
  accepted: bool
  acceptedAt: MonoTime
  forceTerm, forceKill: bool
  termSent, killSent: bool
  termAt, killAt: MonoTime

proc level(s: Stop): int =
  signals() - s.base + 1

proc escalate(s: var Stop, lg: var Logosd, n: Node) =
  if lg.pid <= 0 or lg.checkEnded(n):
    return
  let l = s.level
  if (l >= 2 or s.forceTerm) and not s.termSent and not s.killSent:
    say("lcn-node: SIGTERM to logosd (pid " & $lg.pid & "): its own shutdown")
    discard kill(lg.pid, SIGTERM)
    s.termSent = true
    s.termAt = getMonoTime()
  if (l >= 3 or s.forceKill) and not s.killSent:
    say("lcn-node: SIGKILL to logosd (pid " & $lg.pid & ")")
    discard kill(lg.pid, SIGKILL)
    s.killSent = true
    s.killAt = getMonoTime()

proc stopNode(n: Node, lg: var Logosd, base: int): bool =
  ## Runs `daemon stop --wait` directly: W3-S preparations in `daemon-config.cbor`
  ## instruct the orchestrator to prepare `storage` and `delivery` cleanly before
  ## shutting down. No `module stop`, so all intents stay `requested` (F2).
  var s = Stop(base: base)
  let t0 = getMonoTime()
  let hosts = hostsOf(lg.pid)
  say(
    "lcn-node: stopping the node: logosd (pid " & $lg.pid & ") with " & $hosts.len &
      " Module Hosts (Ctrl+C again: SIGTERM to logosd; a third time: SIGKILL)"
  )
  s.escalate(lg, n)
  if not lg.checkEnded(n) and s.level < 2:
    say("--- daemon stop --wait")
    let t = getMonoTime()
    let o = n.ctl(
      ["daemon", "stop", "--wait"], (DaemonStopMs - 1000) div 2, abortAt = base + 1,
      limitMs = DaemonStopMs,
    )
    let w = why(o)
    if o.code == 0:
      s.accepted = true
      s.acceptedAt = t
      say(o.output.strip)
      say("the control socket went " & secs(t) & " after the stop was sent")
    elif not o.aborted and not o.timedOut and "did not stop within" in w:
      s.accepted = true
      s.acceptedAt = t
      say("the shutdown was accepted; the control socket is still there after " & secs(t))
    elif not o.aborted and not o.timedOut and w.startsWith("no daemon"):
      s.accepted = true
      s.acceptedAt = t
      say("no daemon answers: the shutdown is already running (" & w & ")")
    elif not o.aborted:
      say("daemon stop could not be delivered (" & w & ")")
      s.forceTerm = true
  while not lg.checkEnded(n):
    s.escalate(lg, n)
    let now = getMonoTime()
    if s.killSent:
      if (now - s.killAt).ms > KillWaitMs:
        say("lcn-node: logosd (pid " & $lg.pid & ") has not ended after SIGKILL")
        break
    elif s.accepted or s.termSent:
      let since = (if s.accepted: s.acceptedAt else: s.termAt)
      if not s.forceKill and (now - since).ms > LogosdExitMs:
        say(
          "logosd has not ended " & $(LogosdExitMs div 1000) & " s after " &
            (if s.accepted: "the accepted stop" else: "SIGTERM")
        )
        s.forceKill = true
    elif (now - t0).ms > LogosdExitMs:
      say("logosd has not ended, and its pid is not known: nothing more is sent")
      break
    os.sleep(100)
  if lg.ended:
    let since =
      if s.accepted: " (" & secs(s.acceptedAt) & " after the stop was sent)"
      else: " (" & secs(t0) & " after the stop began)"
    if lg.own:
      say("logosd " & describeStatus(lg.status) & since)
    else:
      say("logosd ended" & since)
  let t = getMonoTime()
  let hostDeadline = t + initDuration(milliseconds = HostWaitMs)
  var left = hostsOf(lg.pid)
  while left.len > 0 and getMonoTime() < hostDeadline:
    os.sleep(200)
    left = hostsOf(lg.pid)
  if hangups > 1:
    say("(SIGHUP came " & $hangups & " times; the repeats were ignored)")
  if left.len == 0:
    say("no Module Host left (" & secs(t) & ")")
    return lg.ended
  for (pid, cmd) in left:
    say("Module Host left: pid " & $pid & ": " & cmd)
  say("stop each with: kill <pid>")
  false

# Start --------------------------------------------------------------------------------

type Waited = enum
  wReady
  wStopped
  wFailed
  wInterrupted
  wEnded

proc classification(r: JsonNode): string =
  result = r{"failure"}.getStr
  let reason = r{"reason"}
  if not reason.isNil and reason.kind != JNull:
    let t = (if reason.kind == JString: reason.getStr else: $reason)
    result.add((if result.len > 0: ": " else: "") & t)
  if result.len == 0:
    result = "no classification"

proc waitReady(
    n: Node, lg: var Logosd, module, instance: string, deadline: MonoTime
): (Waited, string) =
  let st = n.ctl(["module", "status", module, "--instance", instance], 10_000, abortAt = 1)
  if st.aborted:
    return (wInterrupted, "")
  if lg.checkEnded(n):
    return (wEnded, "")
  if st.code != 0:
    return (wFailed, "module status " & module & ": " & why(st))
  let r0 = st.reply{"result"}
  if r0{"execution", "intent"}.getStr == "stopped":
    return (wStopped, "")
  let rev0 = text(r0{"execution", "revision"})
  var waiting = ""
  proc notRecovered(cls: string): string =
    "the orchestrator did not recover " & instance & ": it is still `error` (" & cls &
      ") at the revision it had when logosd started. Recover it with:\n  lcn-node" &
      n.dirArg & " ctl module recover " & instance
  while true:
    let left = (deadline - getMonoTime()).ms
    if left <= 0:
      if waiting.len > 0:
        return (wFailed, notRecovered(waiting))
      return (wFailed, instance & " did not become ready within the startup timeout")
    let w = n.ctl(
      ["module", "wait", module, "--instance", instance, "--state", "ready"],
      int(left),
      abortAt = 1,
    )
    if w.aborted:
      return (wInterrupted, "")
    if lg.checkEnded(n):
      return (wEnded, "")
    if w.code == 0:
      return (wReady, "")
    let r = w.reply{"result"}
    if w.code == 4 and not r.isNil and r{"state"}.getStr == "error":
      if r{"execution", "intent"}.getStr == "stopped":
        return (wStopped, "")
      let cls = classification(r)
      if text(r{"execution", "revision"}) == rev0:
        if waiting.len == 0:
          say(
            instance & " is `error` (" & cls & ") from before this start; waiting for " &
              "the orchestrator to recover it"
          )
        waiting = cls
        os.sleep(500)
        continue
      return (wFailed, instance & " failed: `error` (" & cls & ")")
    if w.timedOut or (w.code == 2 and (deadline - getMonoTime()).ms <= 0):
      if waiting.len > 0:
        return (wFailed, notRecovered(waiting))
      return (wFailed, instance & " did not become ready within the startup timeout")
    return (wFailed, instance & ": " & why(w))

proc waitDeliveryRunning(
    n: Node, lg: var Logosd, deadline: MonoTime
): (Waited, string) =
  ## `delivery_module` starts its inner stack asynchronously after `_MODULE_init`
  ## (`ready` != `running`); poll `node_state` until `"running"`.
  while true:
    if signals() > 0:
      return (wInterrupted, "")
    if lg.checkEnded(n):
      return (wEnded, "")
    let left = (deadline - getMonoTime()).ms
    if left <= 0:
      return (wFailed, "delivery did not reach node_state running within the startup timeout")
    let callTimeout = int(min(left, 15_000'i64))
    let r = n.ctl(["call", DeliveryModule, "node_state"], callTimeout, abortAt = 1)
    if r.aborted:
      return (wInterrupted, "")
    if lg.checkEnded(n):
      return (wEnded, "")
    if r.code == 0:
      let res = r.reply{"result"}
      let st = res{"state"}.getStr
      if st == "running":
        return (wReady, "")
      if st == "failed":
        let reason = res{"reason"}.getStr("unknown reason")
        return (wFailed, "delivery inner node failed to start: " & reason)
    os.sleep(200)

proc summary(n: Node, c: NodeConfig, t0: MonoTime) =
  say("")
  say("lcn-node: the node is ready (" & elapsed(t0) & ")")
  let ls = n.ctl(["module", "ls"], 10_000, mode = "--text")
  if ls.code == 0:
    say(ls.output.strip(leading = false))
  say("")
  say("  data directory   " & n.dir)
  say("  session          " & n.session)
  say("  storage          127.0.0.1 (ephemeral port)")
  say("  lez_rln / rln    offline devnet registry (127.0.0.1:9)")
  say("  delivery         127.0.0.1 (ephemeral TCP/QUIC port, RLN -> rln)")
  say("  blockchain       127.0.0.1, swarm port " & $c.port & ", blend port " & $c.blendPort)
  say("  logosd's log     " & n.dir / "logs" / "logosd.err")
  say("  logosctl         lcn-node" & n.dirArg & " ctl call blockchain_module cryptarchia_info")
  say("")
  say("Ctrl+C stops the node (again: SIGTERM to logosd; a third time: SIGKILL).")

proc startAndServe(n: Node, c: NodeConfig, o: Opts): int =
  let t0 = getMonoTime()
  var lg = startLogosd(n)
  say("--- logosd started (pid " & $lg.pid & "); its log: logs/logosd.err")
  let deadline = t0 + initDuration(seconds = o.startupTimeoutS)
  var outcome = wReady
  var failure = ""
  block starting:
    let statusDeadline = t0 + initDuration(milliseconds = StatusTimeoutMs)
    while true:
      if signals() > 0:
        outcome = wInterrupted
        break starting
      if lg.checkEnded(n):
        outcome = wEnded
        break starting
      let s = n.ctl(["status"], 2000, abortAt = 1)
      if s.aborted:
        outcome = wInterrupted
        break starting
      if s.code == 0:
        break
      if getMonoTime() > statusDeadline:
        outcome = wFailed
        failure = "logosd did not answer status within " & $(StatusTimeoutMs div 1000) & " s"
        break starting
      os.sleep(200)
    say(
      "--- logosd answers; waiting for storage, lez_rln, rln, delivery, and blockchain " &
        "(at most " & $o.startupTimeoutS & " s)"
    )
    for (module, instance) in Instances:
      let (w, text) = n.waitReady(lg, module, instance, deadline)
      case w
      of wReady:
        say(instance & " (" & module & ") is ready (" & elapsed(t0) & ")")
        if instance == DeliveryInstance:
          let (dw, dtext) = n.waitDeliveryRunning(lg, deadline)
          case dw
          of wReady:
            say("delivery (" & DeliveryModule & ") is running (" & elapsed(t0) & ")")
          else:
            outcome = dw
            failure = dtext
            break starting
      of wStopped:
        say(
          instance & " (" & module & ") is stopped: its intent is `stopped`, so logosd " &
            "leaves it unloaded. Start it with:\n  lcn-node" & n.dirArg & " ctl module start " &
            module & " --instance " & instance
        )
      else:
        outcome = w
        failure = text
        break starting

  case outcome
  of wInterrupted:
    say("lcn-node: " & signalName(firstSignal) & " during the start")
    discard n.stopNode(lg, 1)
    return interruptedStatus()
  of wEnded, wFailed:
    if outcome == wEnded:
      say("lcn-node: logosd " & describeStatus(lg.status) & " during the start")
    else:
      say("lcn-node: the start failed: " & failure)
    if previousLogosd.len > 0:
      say("  (another logosd build last ran this directory: " & previousLogosd & ")")
    say("logs/logosd.err ends:")
    say(n.logTail())
    discard n.stopNode(lg, signals())
    return 1
  else:
    discard

  n.summary(c, t0)
  while true:
    if signals() > 0:
      say("")
      say("lcn-node: " & signalName(firstSignal))
      let clean = n.stopNode(lg, 1)
      let code = (if lg.ended: exitCodeOf(lg.status) else: 1)
      return (if code == 0 and not clean: 1 else: code)
    if lg.checkEnded(n):
      say("")
      say("lcn-node: logosd " & describeStatus(lg.status) & "; its log ends:")
      say(n.logTail())
      discard n.stopNode(lg, signals())
      return exitCodeOf(lg.status)
    os.sleep(200)

# Commands -----------------------------------------------------------------------------

proc fingerprintCheck(n: Node, o: Opts): NodeConfig =
  let m = readMarker(n.dir)
  let port = m["choices"]{"blockchain_port"}.getInt
  let blendPort = m["choices"]{"blend_port"}.getInt
  if port <= 0 or port > 65535 or blendPort <= 0 or blendPort > 65535:
    die(n.dir / JsonMarker & " holds no valid ports. Reset the directory.")
  for (given, kept, name) in [
    (o.port, port, "--blockchain-port"), (o.blendPort, blendPort, "--blend-port")
  ]:
    if given > 0 and given != kept:
      die(
        name & " is a first-run choice: " & n.dir & " keeps " & $kept &
          ". lcn-node reset starts again with another."
      )
  result = configOf(n, uint16(port), uint16(blendPort))
  let fp = fingerprint(result)
  var diffs: seq[string]
  var named = false
  for (key, label) in FingerprintNames:
    let kept = m["fingerprint"]{key}.getStr
    if kept != fp[key].getStr:
      diffs.add(
        "  " & label & ": " & kept & " in the directory, " & fp[key].getStr & " in this build"
      )
      if key notin EntryNames and key != "permissions_blake3":
        named = true
  if diffs.len > 0:
    let only =
      if named: ""
      else:
        "\nNo library, root or declaration differs: another retained fact does (a module " &
          "name, strategy, artifact id, the place of a root, a state assignment, `requires`, " &
          "the requested permissions) or the permission settings a new instance gets."
    die(
      "this build is not the one that made " & n.dir & ":\n" & diffs.join("\n") & only &
        "\nOne data directory, one build: logosd keeps each instance's library, contracts " &
        "and declaration, and refuses a change (G160). Run the build that made the " &
        "directory, or reset it (lcn-node" & n.dirArg & " reset; the devnet's state is lost)."
    )

proc cmdRun(o: Opts) =
  let n = resolveNode(o)
  checkSessionPath(n)
  checkAdx()
  var st = classify(n.dir)
  if st == dsForeign:
    die(
      n.dir & " is not empty and holds no lcn-node marker: lcn-node uses only a new or " &
        "empty directory, or one it made. Name another with --data-dir."
    )
  var c: NodeConfig
  if st == dsLater:
    c = n.fingerprintCheck(o)
  if st == dsMissing:
    try:
      createDir(n.dir.parentDir)
    except CatchableError as e:
      die("cannot make " & n.dir.parentDir & ": " & e.msg)
    if mkdir(cstring(n.dir), Mode(0o700)) != 0 and errno != EEXIST:
      die("cannot make " & n.dir & ": " & $strerror(errno))
  discard lockLauncher(n.dir).valueOr:
    die(error)
  if classify(n.dir) != st and not (st == dsMissing and classify(n.dir) == dsEmpty):
    die(n.dir & " changed while lcn-node started; run it again")
  if sessionHeld(n.session):
    die(
      "a node already runs on " & n.session & " (its launcher is gone). Stop it with: " &
        "lcn-node" & n.dirArg & " stop"
    )
  installSignals()
  if st == dsLater:
    c = n.laterRun(c)
  else:
    if st == dsUnfinished:
      say("lcn-node: " & n.dir & " holds an unfinished first run; it is removed and made again")
      removeEntries(n.dir, lockToo = false)
    c = n.firstRun(o)
  if signals() > 0:
    interruptedBeforeStart()
  checkPorts(c.port, c.blendPort)
  finish(n.startAndServe(c, o))

proc cmdStop(o: Opts) =
  let n = resolveNode(o)
  if not sessionHeld(n.session):
    say("lcn-node: no node runs on " & n.session)
    quit(0)
  installSignals()
  var lg = Logosd(own: false)
  try:
    let pid = parseInt(readFile(n.dir / "logs" / "logosd.pid").strip)
    let args = commandOf(pid).splitWhitespace
    if args.len > 2 and args[0].extractFilename == "logosd":
      for i in 1 ..< args.high:
        if args[i] == "--session-dir" and args[i + 1] == n.session:
          lg.pid = Pid(pid)
  except CatchableError:
    discard
  if lg.pid <= 0:
    say(
      "lcn-node: logs/logosd.pid names no logosd of this session; the stop cannot " &
        "escalate or check its Module Hosts"
    )
  let clean = n.stopNode(lg, 0)
  quit(if lg.ended and clean: 0 else: 1)

proc cmdCtl(o: Opts) =
  let n = resolveNode(o, needBuild = false)
  if not fileExists(n.dir / JsonMarker):
    die(
      n.dir & " holds no " & JsonMarker & ": no node was made there (lcn-node" & n.dirArg &
        " makes one)"
    )
  let logosctl = envPath("LCN_NODE_LOGOSCTL")
  let argv = @[logosctl, "--session-dir", n.session] & o.rest
  let cargv = allocCStringArray(argv)
  discard execv(cstring(logosctl), cargv)
  die("cannot run " & logosctl & ": " & $strerror(errno))

proc cmdReset(o: Opts) =
  let n = resolveNode(o, needBuild = false)
  if not dirExists(n.dir):
    die(n.dir & " does not exist: nothing to reset")
  let st = classify(n.dir)
  if st notin {dsLater, dsUnfinished}:
    die(
      n.dir & " holds no lcn-node marker (" & JsonMarker & " or " & CreatingMarker &
        "): reset removes only what lcn-node made"
    )
  let fd = lockLauncher(n.dir).valueOr:
    die(error & ": stop it first")
  if sessionHeld(n.session):
    die("a node runs on " & n.session & ": stop it first (lcn-node" & n.dirArg & " stop)")
  say("lcn-node reset removes from " & n.dir & ":")
  say("  session/ (logosd's session: the devnet's chain and all module state),")
  say("  config/, logs/, " & JsonMarker & ", and the launcher's lock;")
  say("  then the directory itself, if nothing else is left in it.")
  if not o.yes:
    try:
      stdout.write("Type reset to go on: ")
      stdout.flushFile()
    except IOError:
      discard
    var answer = ""
    try:
      answer = stdin.readLine()
    except CatchableError:
      discard
    if answer.strip != "reset":
      die("not confirmed: nothing was removed")
  removeEntries(n.dir, lockToo = true)
  discard posix.close(fd)
  var empty = true
  for kind, p in walkDir(n.dir):
    empty = false
  if empty:
    try:
      removeDir(n.dir)
      say("removed " & n.dir)
    except CatchableError as e:
      warn("the empty directory " & n.dir & " was kept: " & e.msg)
  else:
    say("removed lcn-node's entries; " & n.dir & " holds other files and is kept")

proc parseArgs(): Opts =
  result.startupTimeoutS = DefaultStartupTimeoutS
  let args = commandLineParams()
  var i = 0
  while i < args.len:
    let a = args[i]
    if result.cmd == "ctl":
      result.rest.add(a)
      inc i
      continue
    if a == "-h" or a == "--help":
      say(Usage)
      quit(0)
    if a.startsWith("--"):
      let eq = a.find('=')
      let key = (if eq > 0: a[2 ..< eq] else: a[2 .. ^1])
      proc value(): string =
        if eq > 0:
          return a[eq + 1 .. ^1]
        if i + 1 >= args.len:
          die("--" & key & " needs a value")
        inc i
        args[i]
      proc number(lo, hi: int): int =
        let v = value()
        try:
          result = parseInt(v)
        except ValueError:
          die("--" & key & " takes a number, not " & v)
        if result < lo or result > hi:
          die("--" & key & " is " & $lo & " to " & $hi)
      case key
      of "data-dir":
        result.dataDir = value()
        if result.dataDir.len == 0:
          die("--data-dir needs a directory")
      of "startup-timeout":
        result.startupTimeoutS = number(1, 86_400)
      of "blockchain-port":
        result.port = number(1, 65_535)
      of "blend-port":
        result.blendPort = number(1, 65_535)
      of "yes":
        if eq > 0:
          die("--yes takes no value")
        result.yes = true
      else:
        die("unknown option " & a & "\n" & Usage)
      result.given.add(key)
    elif result.cmd.len == 0:
      if a notin ["run", "stop", "ctl", "reset"]:
        die("unknown command " & a & "\n" & Usage)
      result.cmd = a
    else:
      die("unexpected argument " & a & "\n" & Usage)
    inc i
  if result.cmd.len == 0:
    result.cmd = "run"
  let allowed =
    case result.cmd
    of "run": @["data-dir", "startup-timeout", "blockchain-port", "blend-port"]
    of "reset": @["data-dir", "yes"]
    else: @["data-dir"]
  for k in result.given:
    if k notin allowed:
      die("--" & k & " is not an option of " & result.cmd)
  if result.port > 0 and result.port == result.blendPort:
    die("--blockchain-port and --blend-port must differ")

proc main() =
  dieName = "lcn-node"
  let o = parseArgs()
  try:
    case o.cmd
    of "run": cmdRun(o)
    of "stop": cmdStop(o)
    of "ctl": cmdCtl(o)
    of "reset": cmdReset(o)
    else: die(Usage)
  except CatchableError as e:
    die(e.msg)

main()
