/* spike_mobile_host (mobile plan M2.2, the emulator and the simulator): the desktop spike's
 * shape on a phone, with the SDKs' example modules. One plain executable links
 * liblogos_runtime (core's phone build), M1.8's Rust meter_module, M1.7's C++ greeter_module
 * and spike_module (`-d:spikeMobile`), registers each `direct_static` through the table
 * `lcn-common static-table` wrote from its linker list, and drives spike_module, the
 * orchestration instance, through `lcn_spike_run`. No dlopen, no dlsym.
 *
 *   spike_mobile_host CONFIG
 *
 * Built with -DSPIKE_LIBRARY it is the function `spike_mobile_host(config)` alone, which the
 * app's own process calls (spike_native_activity.c).
 *
 * Steps: spike_module initializes; it starts meter-1 and greeter-1 through Runtime Control,
 * each to ready; it calls meter.read and greeter.greet over routes. Before create, after
 * start, once every instance is running, after the steps and after destroy it prints the
 * signal dispositions 1-31 (and whether they still equal those before create, G340), the
 * open descriptors and the threads, and the descriptor limit; the descriptors themselves
 * before create, while running and after destroy. Exit 0 when every step passed. */

#define _GNU_SOURCE

#include "spike_probe.h"
#include "spike_module_static.h"
#include "meter_module_static.h"
#include "greeter_module_static.h"

int spike_mobile_host(const char *config_path) {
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
    all &= step("step 1", "start", "meter_module meter-1");
    all &= step("step 1", "start", "greeter_module greeter-1");
    if (all) {
      snapshot("every instance running", 1);
      list_fds("every instance running");
      step("step 2", "meter", "1");
      step("step 2", "greeter", "m22");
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
  printf("spike_mobile_host: %d failures\n", failures);
  return failures == 0 ? 0 : 1;
}

#ifndef SPIKE_LIBRARY
int main(int argc, char **argv) {
  if (argc != 2) {
    fprintf(stderr, "usage: spike_mobile_host CONFIG\n");
    return 2;
  }
  setvbuf(stdout, NULL, _IOLBF, 0);
  return spike_mobile_host(argv[1]);
}
#endif
