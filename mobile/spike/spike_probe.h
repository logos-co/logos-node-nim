/* spike_probe.h (mobile plan M2.2): what the spike's hosts print about their own process, on
 * every system they run on (desktop, the Android emulator, the iOS simulator): the signal
 * dispositions 1-31 and whether they still equal those before create (G340), the open
 * descriptors and what each is, the threads, and the descriptor limit; and the one step call
 * into spike_module, `lcn_spike_run`. Included once, by the host's one C file. */

#ifndef SPIKE_PROBE_H
#define SPIKE_PROBE_H

#include <dirent.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/param.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <mach/mach.h>
#endif

#include "logos_runtime.h"

int lcn_spike_run(const char *step, const char *arg, char *out, size_t out_len);

#define NSIG_SHOWN 31

typedef struct {
  void *handler;
  int flags;
} disposition_t;

static disposition_t before_create[NSIG_SHOWN + 1];
static int failures = 0;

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

static void show_disposition(int s, const disposition_t *x) {
  if (x->handler == (void *)SIG_DFL)
    printf(" %d=DFL", s);
  else if (x->handler == (void *)SIG_IGN)
    printf(" %d=IGN", s);
  else if (x->handler == (void *)-2)
    printf(" %d=n/a", s);
  else
    printf(" %d=handler(%p,flags=0x%x)", s, x->handler, x->flags);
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
  return n - 1; /* the directory's own descriptor */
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

/* Each open descriptor from 3 up, and what it is: the link /proc gives on Linux and Android;
 * on Apple systems a socket, a pipe, the path of a file, or the mode of anything else (a
 * kqueue shows as mode 0). */
static void list_fds(const char *when) {
  printf("descriptors %s:", when);
  int shown = 0;
  for (int fd = 3; fd < 65536; fd++) {
    struct stat st;
    if (fstat(fd, &st) != 0) continue;
    shown++;
#ifdef __APPLE__
    char path[MAXPATHLEN];
    if (S_ISSOCK(st.st_mode))
      printf(" %d=socket", fd);
    else if (S_ISFIFO(st.st_mode))
      printf(" %d=pipe", fd);
    else if (fcntl(fd, F_GETPATH, path) == 0)
      printf(" %d=%s", fd, path);
    else
      printf(" %d=mode-0%o", fd, (unsigned)st.st_mode);
#else
    char link[64], target[512];
    snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
    ssize_t n = readlink(link, target, sizeof target - 1);
    if (n < 0) {
      printf(" %d=?", fd);
    } else {
      target[n] = 0;
      printf(" %d=%s", fd, target);
    }
#endif
  }
  if (shown == 0) printf(" none beyond 0-2");
  printf("\n");
}

static void snapshot(const char *when, int compare) {
  disposition_t now[NSIG_SHOWN + 1];
  read_dispositions(now);
  struct rlimit rl;
  getrlimit(RLIMIT_NOFILE, &rl);
  printf("== %s: descriptors %d, threads %d, descriptor limit %llu (hard %llu)\n", when,
         count_fds(), count_threads(), (unsigned long long)rl.rlim_cur,
         (unsigned long long)rl.rlim_max);
  printf("signals %s:", when);
  for (int s = 1; s <= NSIG_SHOWN; s++) show_disposition(s, &now[s]);
  printf("\n");
  if (compare) {
    int diff = 0;
    for (int s = 1; s <= NSIG_SHOWN; s++) {
      if (now[s].handler != before_create[s].handler || now[s].flags != before_create[s].flags) {
        printf("signal %d (%s) changed since before create:", s, strsignal(s));
        show_disposition(s, &before_create[s]);
        printf(" ->");
        show_disposition(s, &now[s]);
        printf("\n");
        diff++;
      }
    }
    printf("signal dispositions %s: %s\n", when,
           diff == 0 ? "equal to those before create" : "CHANGED");
    if (diff != 0) failures++;
  }
  fflush(stdout);
}

static int ok(const char *what, logos_result_t r) {
  printf("%s: %s", what, r.code == LOGOS_OK ? "LOGOS_OK" : "FAILED");
  if (r.code != LOGOS_OK) printf(" (code %d)", (int)r.code);
  if (r.message != NULL) printf(": %s", r.message);
  printf("\n");
  fflush(stdout);
  return r.code == LOGOS_OK;
}

static int step(const char *label, const char *name, const char *arg) {
  char out[8192];
  out[0] = 0;
  int rc = lcn_spike_run(name, arg, out, sizeof out);
  printf("%s [%s %s]: %s: %s\n", label, name, arg, rc == 0 ? "PASS" : "FAIL", out);
  fflush(stdout);
  if (rc != 0) failures++;
  return rc == 0;
}



#endif
