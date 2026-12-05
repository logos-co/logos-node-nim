/* spike_host (mobile plan M2.2, §5 steps 1-5 and 8): one program that links liblogos_runtime
 * and the module libraries as they are, registers each `direct_static` through the table
 * `lcn-common static-table` wrote from its linker list, and drives spike_module, the
 * orchestration instance, through `lcn_spike_run`. No dlopen, no dlsym.
 *
 *   spike_host CONFIG SYNC_DIR
 *
 * SYNC_DIR is where it meets the driver (run-desktop.sh), which runs the second delivery
 * node: the host writes `subscribed` once subscribed, and the driver writes `peer-heard`
 * once the peer heard the host's message. Exit 0 when every step passed.
 *
 * It prints, before create, after start, once every instance is running, after the steps
 * and after destroy: the signal dispositions (1-31), the open descriptors, the threads and
 * the descriptor limit, and whether the dispositions after start equal those before create
 * (G340). */

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <dirent.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <mach/mach.h>
#endif

#include "logos_runtime.h"
#include "spike_module_static.h"
#include "storage_module_static.h"
#include "delivery_module_static.h"
#include "rln_module_static.h"
#include "openmetrics_module_static.h"

#include "spike_probe.h"

static int quiet_step(const char *name, const char *arg, char *out, size_t len) {
  return lcn_spike_run(name, arg, out, len) == 0;
}

static int exists(const char *dir, const char *name) {
  char p[4096];
  struct stat st;
  snprintf(p, sizeof p, "%s/%s", dir, name);
  return stat(p, &st) == 0;
}

static void touch(const char *dir, const char *name) {
  char p[4096];
  snprintf(p, sizeof p, "%s/%s", dir, name);
  FILE *f = fopen(p, "w");
  if (f != NULL) fclose(f);
}

static void sleep_ms(int ms) {
  struct timespec ts = {ms / 1000, (long)(ms % 1000) * 1000000L};
  nanosleep(&ts, NULL);
}

/* §5 step 5: GET /metrics on 127.0.0.1:port with a plain socket. */
static int read_metrics(int port, char *buf, size_t cap) {
  int s = socket(AF_INET, SOCK_STREAM, 0);
  if (s < 0) return -1;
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
  buf[n] = 0;
  close(s);
  return (int)n;
}

static void show_lines_with(const char *text, const char *needle, int max) {
  const char *p = text;
  int shown = 0;
  while (shown < max && (p = strstr(p, needle)) != NULL) {
    const char *b = p;
    while (b > text && b[-1] != '\n') b--;
    const char *e = strchr(p, '\n');
    int len = e ? (int)(e - b) : (int)strlen(b);
    printf("  %.*s\n", len > 200 ? 200 : len, b);
    shown++;
    p = e ? e : p + strlen(p);
  }
}

int main(int argc, char **argv) {
  if (argc != 3) return 2;
  const char *sync = argv[2];
  FILE *f = fopen(argv[1], "rb");
  if (f == NULL) return 2;
  static uint8_t buf[1 << 20];
  size_t len = fread(buf, 1, sizeof buf, f);
  fclose(f);
  setvbuf(stdout, NULL, _IOLBF, 0);

  read_dispositions(before_create);
  snapshot("before create", 0);
  list_fds("before create");

  logos_runtime_config_t config = {LOGOS_RUNTIME_HOST_ABI_VERSION, sizeof config,
                                   LCN_RUNTIME_CONFIG_FORMAT_APP_V1, buf, len};
  logos_runtime_t *runtime = NULL;
  if (!ok("logos_runtime_create", logos_runtime_create(&config, &runtime))) return 1;
  const logos_runtime_native_binding_t *tables[] = {
      &lcn_spike_module_static_binding,    &lcn_storage_module_static_binding,
      &lcn_delivery_module_static_binding, &lcn_rln_module_static_binding,
      &lcn_openmetrics_module_static_binding,
  };
  for (size_t i = 0; i < sizeof tables / sizeof tables[0]; i++) {
    const logos_runtime_native_binding_t *b = tables[i];
    printf("table %s: abi_version %u, %zu symbols:", b->binding, (unsigned)b->abi_version,
           b->symbol_count);
    for (size_t k = 0; k < b->symbol_count; k++) printf(" %s", b->symbols[k].name);
    printf("\n");
    char what[256];
    snprintf(what, sizeof what, "logos_runtime_register_binding(\"%s\")", b->binding);
    if (!ok(what, logos_runtime_register_binding(runtime, b))) return 1;
  }
  int started = ok("logos_runtime_start", logos_runtime_start(runtime));
  snapshot("after start", 1);

  if (started && step("step 1", "wait-init", "60")) {
    /* §5 step 1: every instance reaches running. */
    int all = 1;
    all &= step("step 1", "start", "storage_module storage");
    all &= step("step 1", "start", "delivery_module delivery");
    all &= step("step 1", "start", "rln_module rln");
    all &= step("step 1", "start", "openmetrics_module openmetrics");
    snapshot("every instance running", 1);
    list_fds("every instance running");
    if (all) {
      /* §5 step 2: 1 MiB put and read back through storage_module's route. */
      step("step 2", "storage", "");

      /* §5 step 3: publish to and receive from the second delivery node (no RLN). */
      step("step 3", "delivery-info", "");
      if (step("step 3", "delivery-subscribe", "/lcn/m22/b2a/proto")) {
        touch(sync, "subscribed");
        step("step 3 (peer to host)", "delivery-wait", "/lcn/m22/b2a/proto 120");
      }
      char out[8192];
      int heard = 0;
      int sent = 0;
      for (int i = 0; i < 60 && !heard; i++) {
        char arg[128];
        snprintf(arg, sizeof arg, "/lcn/m22/a2b/proto m22-a2b-%02d", i);
        if (quiet_step("delivery-send", arg, out, sizeof out)) sent++;
        for (int k = 0; k < 10 && !heard; k++) {
          sleep_ms(200);
          heard = exists(sync, "peer-heard");
        }
      }
      printf("step 3 (host to peer): %s: %d sends; the peer %s\n", heard ? "PASS" : "FAIL", sent,
             heard ? "heard one (run-desktop.sh shows which)" : "heard none in 120 s");
      if (!heard) failures++;

      /* §5 step 4: a keystore with no registries; validate_proof answers not_ready. */
      step("step 4", "rln", "");

      /* §5 step 5: openmetrics answers on 127.0.0.1 with storage's and delivery's metrics. */
      if (quiet_step("openmetrics", "", out, sizeof out)) {
        printf("step 5 [openmetrics get_info]: %s\n", out);
        int port = 0;
        char running[16], host[64];
        if (sscanf(out, "%15s %63s %d", running, host, &port) == 3 && port > 0) {
          static char metrics[1 << 20];
          int n = -1;
          int storage_seen = 0, delivery_seen = 0;
          for (int tries = 0; tries < 20; tries++) {
            n = read_metrics(port, metrics, sizeof metrics);
            storage_seen = n > 0 && strstr(metrics, "module=\"storage\"") != NULL;
            delivery_seen = n > 0 && strstr(metrics, "module=\"delivery\"") != NULL;
            if (storage_seen && delivery_seen) break;
            sleep_ms(500);
          }
          printf("step 5 [GET 127.0.0.1:%d/metrics, plain socket]: %s: %d bytes, "
                 "module=\"storage\" %s, module=\"delivery\" %s\n",
                 port, storage_seen && delivery_seen ? "PASS" : "FAIL", n,
                 storage_seen ? "present" : "ABSENT", delivery_seen ? "present" : "ABSENT");
          show_lines_with(metrics, "module=\"storage\"", 3);
          show_lines_with(metrics, "module=\"delivery\"", 3);
          if (!(storage_seen && delivery_seen)) failures++;
        } else {
          printf("step 5: FAIL: get_info gave no port\n");
          failures++;
        }
      } else {
        printf("step 5 [openmetrics get_info]: FAIL: %s\n", out);
        failures++;
      }
    } else {
      failures++;
    }
    snapshot("after the steps", 1);
  } else {
    failures++;
  }

  if (!ok("logos_runtime_request_shutdown", logos_runtime_request_shutdown(runtime))) return 1;
  if (!ok("logos_runtime_wait_for_shutdown", logos_runtime_wait_for_shutdown(runtime)))
    return 1;
  if (!ok("logos_runtime_destroy", logos_runtime_destroy(runtime))) return 1;
  snapshot("after destroy", 1);
  list_fds("after destroy");
  printf("spike_host: %d failures\n", failures);
  return failures == 0 ? 0 : 1;
}
