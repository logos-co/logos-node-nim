package co.logos.m27demo;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.os.IBinder;
import android.os.Process;
import android.util.Log;
import java.io.BufferedReader;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Foreground Service (foregroundServiceType="dataSync") owning the single Logos Core Runtime
 * lifetime for this process [F2]. Outlives MainActivity across backgrounding and activity finish.
 */
public final class DemoService extends Service {
  private static final String TAG = "M27DemoService";
  private static final String CHANNEL_ID = "logos_m27_demo";
  private static final int NOTIF_ID = 1;

  private static final AtomicBoolean sStarted = new AtomicBoolean(false);
  private static volatile String sStatus = "initializing";

  public static String getStatus() {
    return sStatus;
  }

  @Override
  public void onCreate() {
    super.onCreate();
    NotificationChannel channel =
        new NotificationChannel(
            CHANNEL_ID, "Logos M2.7 Demo", NotificationManager.IMPORTANCE_LOW);
    NotificationManager nm = getSystemService(NotificationManager.class);
    if (nm != null) {
      nm.createNotificationChannel(channel);
    }
  }

  @Override
  public int onStartCommand(Intent intent, int flags, int startId) {
    Notification notif =
        new Notification.Builder(this, CHANNEL_ID)
            .setContentTitle("Logos M2.7 Demo")
            .setContentText("Runtime service active (pid=" + Process.myPid() + ")")
            .setSmallIcon(android.R.drawable.stat_notify_sync)
            .setOngoing(true)
            .build();
    startForeground(NOTIF_ID, notif, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC);

    if (sStarted.compareAndSet(false, true)) {
      Thread worker = new Thread(null, this::workerLoop, "m27-demo-worker", 4 * 1024 * 1024);
      worker.start();
    }
    return START_NOT_STICKY;
  }

  @Override
  public IBinder onBind(Intent intent) {
    return null;
  }

  private static void writeAtomic(File target, String content) {
    File tmp = new File(target.getParentFile(), target.getName() + ".tmp");
    try (FileOutputStream fos = new FileOutputStream(tmp)) {
      fos.write(content.getBytes(StandardCharsets.UTF_8));
      fos.getFD().sync();
    } catch (Exception e) {
      Log.e(TAG, "writeAtomic failed for " + target, e);
      return;
    }
    if (!tmp.renameTo(target)) {
      Log.e(TAG, "renameTo failed: " + tmp + " -> " + target);
    }
  }

  private static List<String> readLines(File f) {
    List<String> lines = new ArrayList<>();
    try (BufferedReader br =
        new BufferedReader(new InputStreamReader(new FileInputStream(f), StandardCharsets.UTF_8))) {
      String line;
      while ((line = br.readLine()) != null) {
        lines.add(line);
      }
    } catch (Exception e) {
      Log.e(TAG, "readLines failed for " + f, e);
    }
    return lines;
  }

  private static String lineAt(List<String> lines, int idx) {
    return idx < lines.size() ? lines.get(idx) : "";
  }

  private void workerLoop() {
    int pid = Process.myPid();
    File filesDir = getFilesDir();
    File runDir = new File(filesDir, "run");
    File logDir = new File(filesDir, "logs");
    File cmdDir = new File(filesDir, "cmd");
    File stateDir = new File(filesDir, "state");
    runDir.mkdirs();
    logDir.mkdirs();
    cmdDir.mkdirs();
    stateDir.mkdirs();

    String epDir = new File(new File(runDir, "work"), "endpoints").getAbsolutePath();
    Log.i(TAG, "starting Runtime in pid=" + pid + " runDir=" + runDir.getAbsolutePath());
    int startRc =
        DemoJni.nativeStart(getAssets(), runDir.getAbsolutePath(), logDir.getAbsolutePath());
    DemoJni.nativeListEndpoints("after start", epDir);

    sStatus = (startRc == 0) ? ("running (pid=" + pid + ")") : ("start_failed rc=" + startRc);
    writeAtomic(new File(stateDir, "started"), "PID=" + pid + "\nRC=" + startRc + "\n");
    Log.i(TAG, "startup finished rc=" + startRc + " pid=" + pid);

    File reqFile = new File(cmdDir, "req");
    int[] rcOut = new int[1];
    while (true) {
      if (!reqFile.exists()) {
        try {
          Thread.sleep(100);
        } catch (InterruptedException ignored) {
          // Keep serving commands until explicitly shut down.
        }
        continue;
      }
      List<String> lines = readLines(reqFile);
      reqFile.delete();
      if (lines.size() < 2) {
        continue;
      }
      String id = lineAt(lines, 0).trim();
      String op = lineAt(lines, 1).trim();
      String label = lineAt(lines, 2);
      String stepName = lineAt(lines, 3);
      String arg = lineAt(lines, 4);

      if ("shutdown".equals(op)) {
        sStatus = "shutting_down (pid=" + pid + ")";
        writeAtomic(new File(cmdDir, "res." + id), "RC=0\nshutting_down\n");
        Log.i(TAG, "executing clean shutdown (_exit) for pid=" + pid);
        DemoJni.nativeShutdownAndExit(0);
        return;
      }

      rcOut[0] = 0;
      String out = "";
      switch (op) {
        case "step":
          out = DemoJni.nativeStep(label, stepName, arg, rcOut);
          break;
        case "openmetrics":
          out = DemoJni.nativeCheckOpenmetrics(rcOut);
          break;
        case "snapshot":
          rcOut[0] = DemoJni.nativeSnapshot(label);
          out = (rcOut[0] == 0) ? "signals_equal" : "signals_changed";
          break;
        case "endpoints":
          DemoJni.nativeListEndpoints(label, arg.isEmpty() ? epDir : arg);
          out = "listed " + (arg.isEmpty() ? epDir : arg);
          break;
        case "log":
          DemoJni.nativeLog(arg);
          out = "logged";
          break;
        default:
          rcOut[0] = 2;
          out = "unknown op: " + op;
          break;
      }
      sStatus = "last=" + op + ":" + stepName + " rc=" + rcOut[0] + " (pid=" + pid + ")";
      writeAtomic(new File(cmdDir, "res." + id), "RC=" + rcOut[0] + "\n" + out + "\n");
    }
  }
}
