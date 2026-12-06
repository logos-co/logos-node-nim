package co.logos.m27demo;

import android.app.Activity;
import android.content.Intent;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.Process;
import android.widget.ScrollView;
import android.widget.TextView;

/**
 * Thin launcher Activity for the M2.7 Android demo. Starts DemoService (Foreground Service)
 * and never stops it on pause/stop/destroy so the Runtime outlives the Activity [F2].
 */
public final class MainActivity extends Activity {
  private TextView statusView;
  private final Handler handler = new Handler(Looper.getMainLooper());
  private final Runnable refreshTask =
      new Runnable() {
        @Override
        public void run() {
          updateStatus();
          handler.postDelayed(this, 1000);
        }
      };

  @Override
  protected void onCreate(Bundle savedInstanceState) {
    super.onCreate(savedInstanceState);

    ScrollView scroll = new ScrollView(this);
    statusView = new TextView(this);
    statusView.setPadding(32, 48, 32, 48);
    statusView.setTextSize(15f);
    scroll.addView(statusView);
    setContentView(scroll);

    startForegroundService(new Intent(this, DemoService.class));
    updateStatus();
  }

  @Override
  protected void onResume() {
    super.onResume();
    updateStatus();
    handler.postDelayed(refreshTask, 1000);
  }

  @Override
  protected void onPause() {
    super.onPause();
    handler.removeCallbacks(refreshTask);
  }

  private void updateStatus() {
    if (statusView != null) {
      statusView.setText(
          "Logos Core M2.7 Android Demo\n"
              + "Package: "
              + getPackageName()
              + "\n"
              + "PID: "
              + Process.myPid()
              + "\n"
              + "Service: "
              + DemoService.getStatus()
              + "\n");
    }
  }
}
