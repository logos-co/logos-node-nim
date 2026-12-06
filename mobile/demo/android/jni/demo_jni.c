/* demo_jni.c: JNI bridge for the Android M2.7 Demo App (co.logos.m27demo).
 *
 * Reads app-config.cbor from read-only APK assets via AAssetManager_fromJava
 * (Fable ruling 2026-12-05: never from a writable file in files/) and forwards
 * lifecycle and step calls to the shared C host engine (demo_host.c).
 *
 * Compiled with -fvisibility=hidden so only JNIEXPORT functions are exported.
 */

#include <android/asset_manager.h>
#include <android/asset_manager_jni.h>
#include <android/log.h>
#include <jni.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/stat.h>

#include "demo_host.h"

#define LOG_TAG "M27DemoJni"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

static const char *get_utf(JNIEnv *env, jstring s) {
  if (s == NULL) return "";
  const char *p = (*env)->GetStringUTFChars(env, s, NULL);
  return p != NULL ? p : "";
}

static void rel_utf(JNIEnv *env, jstring s, const char *p) {
  if (s != NULL && p != NULL) {
    (*env)->ReleaseStringUTFChars(env, s, p);
  }
}

JNIEXPORT jint JNICALL Java_co_logos_m27demo_DemoJni_nativeStart(
    JNIEnv *env, jclass cls, jobject asset_manager, jstring j_run_dir, jstring j_log_dir) {
  (void)cls;
  const char *run_dir = get_utf(env, j_run_dir);
  const char *log_dir = get_utf(env, j_log_dir);

  if (run_dir[0] != '\0') {
    mkdir(run_dir, 0700);
  }

  AAssetManager *mgr = AAssetManager_fromJava(env, asset_manager);
  if (mgr == NULL) {
    LOGE("AAssetManager_fromJava returned NULL");
    rel_utf(env, j_run_dir, run_dir);
    rel_utf(env, j_log_dir, log_dir);
    return -1;
  }

  AAsset *asset = AAssetManager_open(mgr, "app-config.cbor", AASSET_MODE_BUFFER);
  if (asset == NULL) {
    LOGE("AAssetManager_open(app-config.cbor) failed");
    rel_utf(env, j_run_dir, run_dir);
    rel_utf(env, j_log_dir, log_dir);
    return -2;
  }

  off_t len = AAsset_getLength(asset);
  const void *buf = AAsset_getBuffer(asset);
  if (buf == NULL || len <= 0) {
    LOGE("AAsset_getBuffer(app-config.cbor) failed (len=%ld)", (long)len);
    AAsset_close(asset);
    rel_utf(env, j_run_dir, run_dir);
    rel_utf(env, j_log_dir, log_dir);
    return -3;
  }

  LOGI("loaded read-only APK asset app-config.cbor (%ld bytes)", (long)len);
  int rc = demo_host_start((const uint8_t *)buf, (size_t)len, log_dir);

  char note[256];
  snprintf(note, sizeof note,
           "config source: APK read-only asset app-config.cbor (%zu bytes, AAssetManager)",
           (size_t)len);
  demo_host_log(note);

  AAsset_close(asset);
  rel_utf(env, j_run_dir, run_dir);
  rel_utf(env, j_log_dir, log_dir);
  return (jint)rc;
}

JNIEXPORT jstring JNICALL Java_co_logos_m27demo_DemoJni_nativeStep(
    JNIEnv *env, jclass cls, jstring j_label, jstring j_step, jstring j_arg, jintArray j_rc_out) {
  (void)cls;
  const char *label = get_utf(env, j_label);
  const char *step = get_utf(env, j_step);
  const char *arg = get_utf(env, j_arg);

  char out[8192];
  out[0] = '\0';
  int rc = demo_host_step(label, step, arg, out, sizeof out);

  if (j_rc_out != NULL && (*env)->GetArrayLength(env, j_rc_out) > 0) {
    jint v = (jint)rc;
    (*env)->SetIntArrayRegion(env, j_rc_out, 0, 1, &v);
  }

  rel_utf(env, j_label, label);
  rel_utf(env, j_step, step);
  rel_utf(env, j_arg, arg);
  return (*env)->NewStringUTF(env, out);
}

JNIEXPORT jstring JNICALL Java_co_logos_m27demo_DemoJni_nativeCheckOpenmetrics(
    JNIEnv *env, jclass cls, jintArray j_rc_out) {
  (void)cls;
  char out[1024];
  out[0] = '\0';
  int rc = demo_host_check_openmetrics(out, sizeof out);

  if (j_rc_out != NULL && (*env)->GetArrayLength(env, j_rc_out) > 0) {
    jint v = (jint)rc;
    (*env)->SetIntArrayRegion(env, j_rc_out, 0, 1, &v);
  }

  return (*env)->NewStringUTF(env, out);
}

JNIEXPORT jint JNICALL Java_co_logos_m27demo_DemoJni_nativeSnapshot(
    JNIEnv *env, jclass cls, jstring j_label) {
  (void)cls;
  const char *label = get_utf(env, j_label);
  int rc = demo_host_snapshot(label);
  rel_utf(env, j_label, label);
  return (jint)rc;
}

JNIEXPORT void JNICALL Java_co_logos_m27demo_DemoJni_nativeListEndpoints(
    JNIEnv *env, jclass cls, jstring j_when, jstring j_dir) {
  (void)cls;
  const char *when = get_utf(env, j_when);
  const char *dir = get_utf(env, j_dir);
  demo_host_list_endpoints(when, dir);
  rel_utf(env, j_when, when);
  rel_utf(env, j_dir, dir);
}

JNIEXPORT void JNICALL Java_co_logos_m27demo_DemoJni_nativeLog(
    JNIEnv *env, jclass cls, jstring j_line) {
  (void)cls;
  const char *line = get_utf(env, j_line);
  demo_host_log(line);
  rel_utf(env, j_line, line);
}

JNIEXPORT void JNICALL Java_co_logos_m27demo_DemoJni_nativeShutdownAndExit(
    JNIEnv *env, jclass cls, jint exit_code) {
  (void)env;
  (void)cls;
  demo_host_shutdown_and_exit((int)exit_code);
}
