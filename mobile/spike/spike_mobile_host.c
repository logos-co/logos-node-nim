/* spike_mobile_host (mobile plan M2.2 + C1 stage 2, the emulator and the simulator): the
 * desktop spike's shape on a phone, with the SDKs' example modules. One plain executable links
 * liblogos_runtime (core's phone build), M1.8's Rust meter_module, M1.7's C++ greeter_module
 * and spike_module (`-d:spikeMobile`), registers each `direct_static` through the table
 * `lcn-common static-table` wrote from its linker list, and drives spike_module through
 * `lcn_spike_run`. The library's built-in reference orchestrator (`builtin_orchestrator: true`,
 * G954) is the orchestration instance and starts every module (including the Capability
 * Authority when selected by the policy); spike_module never calls `start_module`. No dlopen,
 * no dlsym.
 *
 *   spike_mobile_host CONFIG [--endpoints DIR]
 *
 * --endpoints DIR: the configuration's endpoint base (runtime.endpoint_dir) when a routing rule
 * selects local transport; the host shows it, and the endpoint directories and sockets the
 * Runtime makes in it (each one's type, mode and owner), before create, after the steps and
 * after destroy.
 *
 * Built with -DSPIKE_LIBRARY it is the function `spike_mobile_host(config, endpoints)` alone
 * (NULL for an option not given), which the app's own process calls (spike_native_activity.c).
 *
 * Steps: the built-in orchestrator starts spike, meter-1 and greeter-1 (and ca first under a
 * capability-authority policy); spike_module initializes, waits for meter-1 and greeter-1 via
 * Runtime Control `get_readiness`, and calls meter.read and greeter.greet over routes. Before
 * create, after start, once every instance is running, after the steps and after destroy it
 * prints the signal dispositions 1-31 (and whether they still equal those before create, G340),
 * the open descriptors and the threads, and the descriptor limit; the descriptors themselves
 * before create, while running and after destroy. Exit 0 when every step passed. */

#define _GNU_SOURCE
#include <errno.h>

#include "spike_probe.h"
#include "spike_module_static.h"
#include "meter_module_static.h"
#include "greeter_module_static.h"

static void show_entry(const char *path) {
  struct stat st;
  if (lstat(path, &st) != 0) {
    printf("  %s: %s\n", path, strerror(errno));
    return;
  }
  const char *type = S_ISDIR(st.st_mode)    ? "directory"
                     : S_ISSOCK(st.st_mode) ? "socket"
                     : S_ISLNK(st.st_mode)  ? "symbolic link"
                     : S_ISREG(st.st_mode)  ? "file"
                                            : "other";
  printf("  %s: %s, mode 0%03o, owner uid %d gid %d\n", path, type, (unsigned)(st.st_mode & 07777),
         (int)st.st_uid, (int)st.st_gid);
}

/* The endpoint base and two levels below it: the endpoint directories and their sockets. */
static void list_endpoints(const char *when, const char *base) {
  if (base == NULL) return;
  printf("endpoints %s (this uid %d):\n", when, (int)geteuid());
  show_entry(base);
  DIR *d = opendir(base);
  if (d == NULL) return;
  struct dirent *e;
  while ((e = readdir(d)) != NULL) {
    if (strcmp(e->d_name, ".") == 0 || strcmp(e->d_name, "..") == 0) continue;
    char p[1024];
    snprintf(p, sizeof p, "%s/%s", base, e->d_name);
    show_entry(p);
    DIR *d2 = opendir(p);
    if (d2 == NULL) continue;
    struct dirent *e2;
    while ((e2 = readdir(d2)) != NULL) {
      if (strcmp(e2->d_name, ".") == 0 || strcmp(e2->d_name, "..") == 0) continue;
      char q[1100];
      snprintf(q, sizeof q, "%s/%s", p, e2->d_name);
      show_entry(q);
    }
    closedir(d2);
  }
  closedir(d);
}

int spike_mobile_host(const char *config_path, const char *endpoints) {
  FILE *f = fopen(config_path, "rb");
  if (f == NULL) {
    printf("spike_mobile_host: cannot open %s\n", config_path);
    return 2;
  }
  static uint8_t buf[1 << 16];
  size_t len = fread(buf, 1, sizeof buf, f);
  fclose(f);
  failures = 0;

  read_dispositions(before_create);
  snapshot("before create", 0);
  list_fds("before create");
  list_endpoints("before create", endpoints);

  logos_runtime_config_t config = {LOGOS_RUNTIME_HOST_ABI_VERSION, sizeof config,
                                   LCN_RUNTIME_CONFIG_FORMAT_APP_V1, buf, len};
  logos_runtime_t *runtime = NULL;
  if (!ok("logos_runtime_create", logos_runtime_create(&config, &runtime))) return 1;
  const logos_runtime_native_binding_t *tables[] = {
      &lcn_spike_module_static_binding,
      &lcn_meter_module_static_binding,
      &lcn_greeter_module_static_binding,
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
    int all = 1;
    all &= step("step 1", "wait-ready", "meter_module meter-1");
    all &= step("step 1", "wait-ready", "greeter_module greeter-1");
    if (all) {
      snapshot("every instance running", 1);
      list_fds("every instance running");
      step("step 2", "meter", "1");
      step("step 2", "greeter", "m22");
      list_endpoints("after the steps", endpoints);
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
  list_endpoints("after destroy", endpoints);
  printf("spike_mobile_host: %d failures\n", failures);
  return failures == 0 ? 0 : 1;
}

#ifndef SPIKE_LIBRARY
int main(int argc, char **argv) {
  const char *endpoints = NULL;
  int i = 2;
  for (; i + 1 < argc; i += 2) {
    if (strcmp(argv[i], "--endpoints") == 0) {
      endpoints = argv[i + 1];
    } else {
      break;
    }
  }
  if (argc < 2 || i != argc) {
    fprintf(stderr, "usage: spike_mobile_host CONFIG [--endpoints DIR]\n");
    return 2;
  }
  setvbuf(stdout, NULL, _IOLBF, 0);
  return spike_mobile_host(argv[1], endpoints);
}
#endif
