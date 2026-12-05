/* spike_native_activity (mobile plan M2.2, Android): the unix-stream probe and the host in the
 * app's own process. m22-spike.apk's one activity is the platform's android.app.NativeActivity
 * (the package has no code of its own); the activity loads libspike_app.so from the app's
 * native-library directory, which links liblogos_runtime and the three module libraries
 * directly (no dlopen, no dlsym of ours), and calls ANativeActivity_onCreate. That process is
 * the one the zygote starts for the app (SELinux domain untrusted_app), not a `run-as` shell
 * (runas_app).
 *
 * ANativeActivity_onCreate starts one thread and returns (the activity's main thread must not
 * block). The thread waits, up to 300 s, for FILES/go, which run-android.sh writes through
 * run-as once the configuration is in place. Its lines: a run's NAME, its CONFIG (relative to
 * FILES), and the endpoint base to show, or "-". The thread removes go, sends stdout and stderr
 * to FILES/NAME.txt, prints the files directory's own mode and owner (as the framework made
 * it), runs spike_unix_probe(FILES) and spike_mobile_host(FILES/CONFIG, base), prints each
 * one's exit status, and last writes FILES/NAME.done ("PROBE HOST"). One Runtime per process
 * lifetime, so each run is a launch of its own. A second onCreate in the same process (the
 * activity made again) starts nothing. */

#define _GNU_SOURCE
#include <android/native_activity.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

int spike_unix_probe(const char *base);
int spike_mobile_host(const char *config_path, const char *endpoints, const char *authority);

static char files[512];
static int started = 0;

static void chomp(char *s) {
  size_t n = strlen(s);
  while (n > 0 && (s[n - 1] == '\n' || s[n - 1] == '\r')) s[--n] = 0;
}

static void *work(void *unused) {
  (void)unused;
  char path[600], name[128] = "", config[256] = "", base[512] = "";
  snprintf(path, sizeof path, "%s/go", files);
  for (int i = 0; i < 1500; i++) {
    FILE *g = fopen(path, "re");
    if (g != NULL) {
      int ok = fgets(name, sizeof name, g) != NULL && fgets(config, sizeof config, g) != NULL &&
               fgets(base, sizeof base, g) != NULL;
      fclose(g);
      if (ok) break;
      name[0] = 0;
    }
    struct timespec t = {0, 200 * 1000 * 1000};
    nanosleep(&t, NULL);
  }
  if (name[0] == 0) return NULL;
  unlink(path);
  chomp(name);
  chomp(config);
  chomp(base);

  snprintf(path, sizeof path, "%s/%s.txt", files, name);
  int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
  if (fd < 0) return NULL;
  dup2(fd, 1);
  dup2(fd, 2);
  close(fd);
  setvbuf(stdout, NULL, _IOLBF, 0);
  printf("== the app's own process: run %s, the activity's thread, files directory %s\n", name,
         files);
  struct stat st;
  if (stat(files, &st) == 0) {
    printf("the files directory, as the framework made it: mode 0%03o, owner uid %d gid %d; this uid "
           "%d\n",
           (unsigned)(st.st_mode & 07777), (int)st.st_uid, (int)st.st_gid, (int)geteuid());
  } else {
    printf("the files directory: stat: %s\n", strerror(errno));
  }
  printf("-- spike_unix_probe %s\n", files);
  int probe = spike_unix_probe(files);
  printf("LCN_PROBE_EXIT=%d\n", probe);
  snprintf(path, sizeof path, "%s/%s", files, config);
  printf("-- spike_mobile_host %s%s%s\n", path, strcmp(base, "-") ? " --endpoints " : "",
         strcmp(base, "-") ? base : "");
  int host = spike_mobile_host(path, strcmp(base, "-") ? base : NULL, NULL);
  printf("LCN_HOST_EXIT=%d\n", host);
  fflush(stdout);
  snprintf(path, sizeof path, "%s/%s.done", files, name);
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
