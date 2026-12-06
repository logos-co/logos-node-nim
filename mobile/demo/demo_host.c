/* demo_host.c: shared C host engine for the Android and iOS M2.7 demo apps
 * (mobile plan §4 M2.7, §5; Fable rulings [F2], [F3], G340). */

#define _GNU_SOURCE
#include "demo_host.h"

#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/param.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <mach/mach.h>
#endif

#include "logos_runtime.h"
#include "demo_module_static.h"
#include "storage_module_static.h"
#include "delivery_module_static.h"
#include "rln_module_static.h"
#include "openmetrics_module_static.h"

int lcn_demo_run(const char *step, const char *arg, char *out, size_t out_len);

#define NSIG_SHOWN 31

typedef struct {
  void *handler;
  int flags;
} disposition_t;

static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static FILE *g_log = NULL;
static logos_runtime_t *g_runtime = NULL;
static int g_runtime_created = 0; /* [F2] at most one Runtime per process lifetime */
static disposition_t g_before_create[NSIG_SHOWN + 1];
static long long g_t0_ms = -1;

static long long now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  long long ms = (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
  if (g_t0_ms < 0) g_t0_ms = ms;
  return ms - g_t0_ms;
}

static void logf_unlocked(const char *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  if (g_log != NULL) {
    vfprintf(g_log, fmt, ap);
    fflush(g_log);
  }
  va_end(ap);
}

void demo_host_log(const char *line) {
  pthread_mutex_lock(&g_mu);
  logf_unlocked("t+%lld ms: %s\n", now_ms(), line ? line : "");
  pthread_mutex_unlock(&g_mu);
}

static void sleep_ms(int ms) {
  struct timespec ts = {ms / 1000, (long)(ms % 1000) * 1000000L};
  nanosleep(&ts, NULL);
}

static void read_dispositions(disposition_t *d) {
  for (int s = 1; s <= NSIG_SHOWN; s++) {
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    if (sigaction(s, NULL, &sa) != 0) {
      d[s].handler = (void *)-2;
      d[s].flags = 0;
      continue;
    }
    d[s].handler = (sa.sa_flags & SA_SIGINFO) ? (void *)sa.sa_sigaction : (void *)sa.sa_handler;
    d[s].flags = sa.sa_flags;
  }
}

static void log_disposition_unlocked(int s, const disposition_t *x) {
  if (x->handler == (void *)SIG_DFL)
    logf_unlocked(" %d=DFL", s);
  else if (x->handler == (void *)SIG_IGN)
    logf_unlocked(" %d=IGN", s);
  else if (x->handler == (void *)-2)
    logf_unlocked(" %d=n/a", s);
  else
    logf_unlocked(" %d=handler(%p,flags=0x%x)", s, x->handler, x->flags);
}

static int count_fds(void) {
#ifdef __APPLE__
  const char *dir = "/dev/fd";
#else
  const char *dir = "/proc/self/fd";
#endif
  DIR *d = opendir(dir);
  if (d == NULL) return -1;
  int n = 0;
  struct dirent *e;
  while ((e = readdir(d)) != NULL)
    if (e->d_name[0] != '.') n++;
  closedir(d);
  return n - 1;
}

static int count_threads(void) {
#ifdef __APPLE__
  thread_act_array_t list;
  mach_msg_type_number_t n = 0;
  if (task_threads(mach_task_self(), &list, &n) != KERN_SUCCESS) return -1;
  for (mach_msg_type_number_t i = 0; i < n; i++) mach_port_deallocate(mach_task_self(), list[i]);
  vm_deallocate(mach_task_self(), (vm_address_t)list, n * sizeof(thread_act_t));
  return (int)n;
#else
  FILE *f = fopen("/proc/self/status", "r");
  if (f == NULL) return -1;
  char line[256];
  int n = -1;
  while (fgets(line, sizeof line, f) != NULL)
    if (strncmp(line, "Threads:", 8) == 0) n = atoi(line + 8);
  fclose(f);
  return n;
#endif
}

static long long read_rss_kb(void) {
#ifdef __APPLE__
  mach_task_basic_info_data_t info;
  mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
  if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &count) != KERN_SUCCESS)
    return -1;
  return (long long)(info.resident_size / 1024);
#else
  FILE *f = fopen("/proc/self/status", "r");
  if (f == NULL) return -1;
  char line[256];
  long long kb = -1;
  while (fgets(line, sizeof line, f) != NULL) {
    if (strncmp(line, "VmRSS:", 6) == 0) {
      kb = atoll(line + 6);
      break;
    }
  }
  fclose(f);
  return kb;
#endif
}

static int snapshot_unlocked(const char *when, int compare) {
  disposition_t now[NSIG_SHOWN + 1];
  read_dispositions(now);
  struct rlimit rl;
  memset(&rl, 0, sizeof rl);
  getrlimit(RLIMIT_NOFILE, &rl);
  long long rss_kb = read_rss_kb();
  logf_unlocked(
      "== %s (t+%lld ms): pid=%d fds=%d threads=%d rss_kb=%lld rlimit_nofile=%llu (hard %llu)\n",
      when, now_ms(), (int)getpid(), count_fds(), count_threads(), rss_kb,
      (unsigned long long)rl.rlim_cur, (unsigned long long)rl.rlim_max);
  logf_unlocked("signals %s:", when);
  for (int s = 1; s <= NSIG_SHOWN; s++) log_disposition_unlocked(s, &now[s]);
  logf_unlocked("\n");
  int diff = 0;
  if (compare) {
    for (int s = 1; s <= NSIG_SHOWN; s++) {
      if (now[s].handler != g_before_create[s].handler ||
          now[s].flags != g_before_create[s].flags) {
        logf_unlocked("signal %d (%s) CHANGED:", s, strsignal(s));
        log_disposition_unlocked(s, &g_before_create[s]);
        logf_unlocked(" ->");
        log_disposition_unlocked(s, &now[s]);
        logf_unlocked("\n");
        diff++;
      }
    }
    logf_unlocked("signal dispositions %s: %s\n", when,
                  diff == 0 ? "equal to those before create" : "CHANGED");
  }
  return diff == 0 ? 0 : 1;
}

int demo_host_snapshot(const char *label) {
  pthread_mutex_lock(&g_mu);
  int rc = snapshot_unlocked(label ? label : "snapshot", 1);
  pthread_mutex_unlock(&g_mu);
  return rc;
}

static int log_result_unlocked(const char *what, logos_result_t r) {
  logf_unlocked("%s: %s", what, r.code == LOGOS_OK ? "LOGOS_OK" : "FAILED");
  if (r.code != LOGOS_OK) logf_unlocked(" (code %d)", (int)r.code);
  if (r.message != NULL) logf_unlocked(": %s", r.message);
  logf_unlocked("\n");
  return r.code == LOGOS_OK;
}

static void show_entry_unlocked(const char *path) {
  struct stat st;
  if (lstat(path, &st) != 0) {
    logf_unlocked("  %s: %s\n", path, strerror(errno));
    return;
  }
  const char *type = S_ISDIR(st.st_mode)    ? "directory"
                     : S_ISSOCK(st.st_mode) ? "socket"
                     : S_ISLNK(st.st_mode)  ? "symbolic link"
                     : S_ISREG(st.st_mode)  ? "file"
                                            : "other";
  logf_unlocked("  %s: %s, mode 0%03o, owner uid %d gid %d\n", path, type,
                (unsigned)(st.st_mode & 07777), (int)st.st_uid, (int)st.st_gid);
}

void demo_host_list_endpoints(const char *when, const char *base) {
  if (base == NULL || base[0] == '\0') return;
  pthread_mutex_lock(&g_mu);
  logf_unlocked("endpoints %s (uid %d):\n", when ? when : "", (int)geteuid());
  show_entry_unlocked(base);
  DIR *d = opendir(base);
  if (d != NULL) {
    struct dirent *e;
    while ((e = readdir(d)) != NULL) {
      if (strcmp(e->d_name, ".") == 0 || strcmp(e->d_name, "..") == 0) continue;
      char p[1024];
      snprintf(p, sizeof p, "%s/%s", base, e->d_name);
      show_entry_unlocked(p);
      DIR *d2 = opendir(p);
      if (d2 == NULL) continue;
      struct dirent *e2;
      while ((e2 = readdir(d2)) != NULL) {
        if (strcmp(e2->d_name, ".") == 0 || strcmp(e2->d_name, "..") == 0) continue;
        char q[1100];
        snprintf(q, sizeof q, "%s/%s", p, e2->d_name);
        show_entry_unlocked(q);
      }
      closedir(d2);
    }
    closedir(d);
  }
  pthread_mutex_unlock(&g_mu);
}

int demo_host_start(const uint8_t *config_bytes, size_t config_len, const char *log_dir) {
  pthread_mutex_lock(&g_mu);
  if (g_runtime_created) {
    logf_unlocked("demo_host_start: REFUSED: second Runtime in same process [F2]\n");
    pthread_mutex_unlock(&g_mu);
    return 1;
  }
  if (config_bytes == NULL || config_len == 0 || log_dir == NULL) {
    pthread_mutex_unlock(&g_mu);
    return 2;
  }

  mkdir(log_dir, 0700);
  char log_path[1024], err_path[1024];
  snprintf(log_path, sizeof log_path, "%s/demo.log", log_dir);
  snprintf(err_path, sizeof err_path, "%s/runtime-stderr.log", log_dir);

  /* Host rule: redirect stderr to the app's log BEFORE logos_runtime_create. */
  int err_fd = open(err_path, O_WRONLY | O_CREAT | O_APPEND, 0600);
  if (err_fd >= 0) {
    dup2(err_fd, STDERR_FILENO);
    if (err_fd != STDERR_FILENO) close(err_fd);
  }

  g_log = fopen(log_path, "a");
  if (g_log != NULL) setvbuf(g_log, NULL, _IOLBF, 0);
  now_ms();
  logf_unlocked("=== demo_host_start (pid=%d, config_len=%zu) ===\n", (int)getpid(), config_len);

  /* Host rule [F3]: ignore SIGPIPE before logos_runtime_create. */
  struct sigaction sa_pipe;
  memset(&sa_pipe, 0, sizeof sa_pipe);
  sa_pipe.sa_handler = SIG_IGN;
  if (sigaction(SIGPIPE, &sa_pipe, NULL) == 0) {
    logf_unlocked("host rule: SIGPIPE set to SIG_IGN before create [F3]\n");
  } else {
    logf_unlocked("host rule: WARNING sigaction(SIGPIPE) failed: %s\n", strerror(errno));
  }

#ifdef __APPLE__
  /* Host rule (iOS): raise soft RLIMIT_NOFILE before logos_runtime_create. */
  struct rlimit rl;
  if (getrlimit(RLIMIT_NOFILE, &rl) == 0) {
    rlim_t before = rl.rlim_cur;
    rlim_t target = 4096;
    if (rl.rlim_max != RLIM_INFINITY && target > rl.rlim_max) target = rl.rlim_max;
    if (rl.rlim_cur < target) {
      rl.rlim_cur = target;
      if (setrlimit(RLIMIT_NOFILE, &rl) == 0) {
        getrlimit(RLIMIT_NOFILE, &rl);
        logf_unlocked("host rule (iOS): raised RLIMIT_NOFILE soft %llu -> %llu (hard %llu)\n",
                      (unsigned long long)before, (unsigned long long)rl.rlim_cur,
                      (unsigned long long)rl.rlim_max);
      } else {
        logf_unlocked("host rule (iOS): setrlimit(%llu) failed: %s\n",
                      (unsigned long long)target, strerror(errno));
      }
    }
  }
#endif

  read_dispositions(g_before_create);
  snapshot_unlocked("before create", 0);

  logos_runtime_config_t config = {LOGOS_RUNTIME_HOST_ABI_VERSION, sizeof config,
                                   LCN_RUNTIME_CONFIG_FORMAT_APP_V1, config_bytes, config_len};
  g_runtime_created = 1;
  if (!log_result_unlocked("logos_runtime_create", logos_runtime_create(&config, &g_runtime))) {
    pthread_mutex_unlock(&g_mu);
    return 1;
  }

  const logos_runtime_native_binding_t *tables[] = {
      &lcn_demo_module_static_binding,        &lcn_storage_module_static_binding,
      &lcn_delivery_module_static_binding,    &lcn_rln_module_static_binding,
      &lcn_openmetrics_module_static_binding,
  };
  for (size_t i = 0; i < sizeof tables / sizeof tables[0]; i++) {
    const logos_runtime_native_binding_t *b = tables[i];
    logf_unlocked("table %s: abi_version %u, %zu symbols\n", b->binding, (unsigned)b->abi_version,
                  b->symbol_count);
    char what[256];
    snprintf(what, sizeof what, "logos_runtime_register_binding(\"%s\")", b->binding);
    if (!log_result_unlocked(what, logos_runtime_register_binding(g_runtime, b))) {
      pthread_mutex_unlock(&g_mu);
      return 1;
    }
  }

  if (!log_result_unlocked("logos_runtime_start", logos_runtime_start(g_runtime))) {
    pthread_mutex_unlock(&g_mu);
    return 1;
  }
  int sig_rc = snapshot_unlocked("after start", 1);
  pthread_mutex_unlock(&g_mu);

  /* §5 step 1: wait for demo_module init and all four modules to reach running. */
  char out[1024];
  int ok = 1;
  ok &= (demo_host_step("step 1", "wait-init", "60", out, sizeof out) == 0);
  if (ok) {
    ok &= (demo_host_step("step 1", "wait-ready", "storage_module storage", out, sizeof out) == 0);
    ok &= (demo_host_step("step 1", "wait-ready", "delivery_module delivery", out, sizeof out) == 0);
    ok &= (demo_host_step("step 1", "wait-ready", "rln_module rln", out, sizeof out) == 0);
    ok &= (demo_host_step("step 1", "wait-ready", "openmetrics_module openmetrics", out,
                          sizeof out) == 0);
  }
  int sig2 = demo_host_snapshot("every instance running (idle)");
  return (ok && sig_rc == 0 && sig2 == 0) ? 0 : 1;
}

int demo_host_step(const char *label, const char *step_name, const char *arg, char *out,
                   size_t out_len) {
  char buf[8192];
  buf[0] = '\0';
  int rc = lcn_demo_run(step_name, arg ? arg : "", buf, sizeof buf);
  if (out != NULL && out_len > 0) {
    size_t n = strlen(buf);
    if (n >= out_len) n = out_len - 1;
    memcpy(out, buf, n);
    out[n] = '\0';
  }
  pthread_mutex_lock(&g_mu);
  logf_unlocked("t+%lld ms: %s [%s %s]: %s: %s\n", now_ms(), label ? label : "step",
                step_name ? step_name : "", arg ? arg : "", rc == 0 ? "PASS" : "FAIL", buf);
  pthread_mutex_unlock(&g_mu);
  return rc;
}

/* Plain native TCP socket GET /metrics on 127.0.0.1:port (§5 step 5). */
static int read_metrics_http(int port, char *buf, size_t cap) {
  int s = socket(AF_INET, SOCK_STREAM, 0);
  if (s < 0) return -1;
  struct timeval tv = {5, 0};
  setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
  setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
  struct sockaddr_in a;
  memset(&a, 0, sizeof a);
  a.sin_family = AF_INET;
  a.sin_port = htons((uint16_t)port);
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  if (connect(s, (struct sockaddr *)&a, sizeof a) != 0) {
    close(s);
    return -1;
  }
  const char *req = "GET /metrics HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n";
  if (write(s, req, strlen(req)) < 0) {
    close(s);
    return -1;
  }
  size_t n = 0;
  ssize_t r;
  while (n + 1 < cap && (r = read(s, buf + n, cap - 1 - n)) > 0) n += (size_t)r;
  buf[n] = '\0';
  close(s);
  return (int)n;
}

static void log_matching_lines_unlocked(const char *text, const char *needle, int max) {
  const char *p = text;
  int shown = 0;
  while (shown < max && (p = strstr(p, needle)) != NULL) {
    const char *b = p;
    while (b > text && b[-1] != '\n') b--;
    const char *e = strchr(p, '\n');
    int len = e ? (int)(e - b) : (int)strlen(b);
    logf_unlocked("  %.*s\n", len > 200 ? 200 : len, b);
    shown++;
    p = e ? e : p + strlen(p);
  }
}

int demo_host_check_openmetrics(char *out, size_t out_len) {
  char info[1024];
  if (demo_host_step("step 5", "openmetrics", "", info, sizeof info) != 0) {
    if (out != NULL && out_len > 0) snprintf(out, out_len, "openmetrics get_info failed: %s", info);
    return 1;
  }
  int port = 0;
  char running[32], host[64];
  if (sscanf(info, "%31s %63s %d", running, host, &port) != 3 || port <= 0) {
    if (out != NULL && out_len > 0) snprintf(out, out_len, "bad openmetrics info: %s", info);
    return 1;
  }
  static char metrics[1 << 20];
  int n = -1, storage_seen = 0, delivery_seen = 0;
  for (int tries = 0; tries < 30; tries++) {
    n = read_metrics_http(port, metrics, sizeof metrics);
    storage_seen = (n > 0 && strstr(metrics, "module=\"storage\"") != NULL);
    delivery_seen = (n > 0 && strstr(metrics, "module=\"delivery\"") != NULL);
    if (storage_seen && delivery_seen) break;
    sleep_ms(500);
  }
  pthread_mutex_lock(&g_mu);
  logf_unlocked("t+%lld ms: step 5 [GET 127.0.0.1:%d/metrics, plain socket]: %s: %d bytes, "
                "module=\"storage\" %s, module=\"delivery\" %s\n",
                now_ms(), port, (storage_seen && delivery_seen) ? "PASS" : "FAIL", n,
                storage_seen ? "present" : "ABSENT", delivery_seen ? "present" : "ABSENT");
  if (n > 0) {
    log_matching_lines_unlocked(metrics, "module=\"storage\"", 3);
    log_matching_lines_unlocked(metrics, "module=\"delivery\"", 3);
  }
  pthread_mutex_unlock(&g_mu);
  if (out != NULL && out_len > 0) {
    snprintf(out, out_len, "port=%d bytes=%d storage=%d delivery=%d", port, n, storage_seen,
             delivery_seen);
  }
  return (storage_seen && delivery_seen) ? 0 : 1;
}

void demo_host_shutdown_and_exit(int exit_code) {
  pthread_mutex_lock(&g_mu);
  int ok = 1;
  if (g_runtime != NULL) {
    ok &= log_result_unlocked("logos_runtime_request_shutdown",
                              logos_runtime_request_shutdown(g_runtime));
    ok &= log_result_unlocked("logos_runtime_wait_for_shutdown",
                              logos_runtime_wait_for_shutdown(g_runtime));
    ok &= log_result_unlocked("logos_runtime_destroy", logos_runtime_destroy(g_runtime));
    g_runtime = NULL;
  }
  snapshot_unlocked("after destroy", 1);
  int final_code = (exit_code == 0 && ok) ? 0 : 1;
  logf_unlocked("DEMO_CLEAN_SHUTDOWN exit=%d (_exit)\n", final_code);
  if (g_log != NULL) {
    fflush(g_log);
    fsync(fileno(g_log));
    fclose(g_log);
    g_log = NULL;
  }
  fflush(stdout);
  fflush(stderr);
  pthread_mutex_unlock(&g_mu);
  /* Host rule [F2]: always terminate with _exit, never exit() or return from main. */
  _exit(final_code);
}
