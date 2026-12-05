/* spike_native_activity (mobile plan M2.2, Android): the unix-stream probe and the host in the
 * app's own process. m22-spike.apk's one activity is the platform's android.app.NativeActivity
 * (the package has no code of its own); the activity loads libspike_app.so from the app's
 * native-library directory, which links liblogos_runtime and the three module libraries
 * directly (no dlopen, no dlsym of ours), and calls ANativeActivity_onCreate. That process is
 * the one the zygote starts for the app (SELinux domain untrusted_app), not a `run-as` shell
 * (runas_app).
 *
 * ANativeActivity_onCreate starts one thread and returns (the activity's main thread must not
 * block). The thread sends stdout and stderr to FILES/activity.txt, runs spike_unix_probe(FILES)
 * and spike_mobile_host(FILES/activity.cbor), prints each one's exit status, and last writes
 * FILES/activity.done ("PROBE HOST"). run-android.sh reads both through run-as and stops the
 * app. A second onCreate in the same process (the activity made again) starts nothing. */

#define _GNU_SOURCE
#include <android/native_activity.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

int spike_unix_probe(const char *base);
int spike_mobile_host(const char *config_path);

static char files[512];
static int started = 0;

static void *work(void *unused) {
  (void)unused;
  char path[600];
  snprintf(path, sizeof path, "%s/activity.txt", files);
  int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
  if (fd < 0) return NULL;
  dup2(fd, 1);
  dup2(fd, 2);
  close(fd);
  setvbuf(stdout, NULL, _IOLBF, 0);
  printf("== the app's own process: the activity's thread, files directory %s\n", files);
  printf("-- spike_unix_probe %s\n", files);
  int probe = spike_unix_probe(files);
  printf("LCN_PROBE_EXIT=%d\n", probe);
  snprintf(path, sizeof path, "%s/activity.cbor", files);
  printf("-- spike_mobile_host %s\n", path);
  int host = spike_mobile_host(path);
  printf("LCN_HOST_EXIT=%d\n", host);
  fflush(stdout);
  snprintf(path, sizeof path, "%s/activity.done", files);
  FILE *f = fopen(path, "we");
  if (f != NULL) {
    fprintf(f, "%d %d\n", probe, host);
    fclose(f);
  }
  return NULL;
}

__attribute__((visibility("default"))) void ANativeActivity_onCreate(ANativeActivity *activity,
                                                                     void *saved_state,
                                                                     size_t saved_state_size) {
  (void)saved_state;
  (void)saved_state_size;
  if (__atomic_exchange_n(&started, 1, __ATOMIC_SEQ_CST)) return;
  snprintf(files, sizeof files, "%s", activity->internalDataPath);
  pthread_t t;
  if (pthread_create(&t, NULL, work, NULL) == 0) pthread_detach(t);
}
