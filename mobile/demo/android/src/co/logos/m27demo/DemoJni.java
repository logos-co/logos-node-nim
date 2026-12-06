package co.logos.m27demo;

import android.content.res.AssetManager;

/**
 * Minimal JNI bridge to libdemo_jni.so (demo_host.c + all five direct_static modules + Runtime).
 * The Android linker resolves the six DT_NEEDED libraries from the APK's lib/<abi>/ directory.
 */
public final class DemoJni {
  static {
    System.loadLibrary("demo_jni");
  }

  private DemoJni() {}

  public static native int nativeStart(AssetManager assets, String runDir, String logDir);

  public static native String nativeStep(String label, String stepName, String arg, int[] rcOut);

  public static native String nativeCheckOpenmetrics(int[] rcOut);

  public static native int nativeSnapshot(String label);

  public static native void nativeListEndpoints(String when, String endpointDir);

  public static native void nativeLog(String line);

  public static native void nativeShutdownAndExit(int exitCode);
}
