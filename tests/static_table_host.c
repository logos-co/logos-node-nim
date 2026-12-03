/* checks.<system>.static-table (mobile plan M2.1): a host that links liblogos_runtime,
 * a Rust module library (meter_module) and a C++ one (greeter_module) at build time,
 * and registers each with the table `lcn-common static-table` wrote from its SDK's
 * linker list (RUNTIME §13.3; LOADER §3 direct_static). It neither loads nor looks up
 * anything: no dlopen, no dlsym.
 *
 *   host CONFIG SNAPSHOT TABLE...   TABLE: meter | greeter
 *
 * create -> register each TABLE -> start -> copy <store>/runtime-state.cbor to SNAPSHOT
 * (when start succeeded) -> request_shutdown -> wait_for_shutdown -> destroy. Exit 0
 * when every call is OK, 3 when start failed and destroy then succeeded, 1 otherwise.
 * M2_STORE names the configuration's store directory. */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "logos_runtime.h"
#include "meter_module_static.h"
#include "greeter_module_static.h"

static int ok(const char *what, logos_result_t r) {
  printf("%s: %s", what, r.code == LOGOS_OK ? "LOGOS_OK" : "FAILED");
  if (r.code != LOGOS_OK) printf(" (code %d)", (int)r.code);
  if (r.message != NULL) printf(": %s", r.message);
  printf("\n");
  fflush(stdout);
  return r.code == LOGOS_OK;
}

static void show(const char *as, const logos_runtime_native_binding_t *b) {
  printf("table %s: binding \"%s\", abi_version %u, struct_size %zu, %zu symbols\n", as,
         b->binding, (unsigned)b->abi_version, b->struct_size, b->symbol_count);
  for (size_t i = 0; i < b->symbol_count; i++) printf("  %s\n", b->symbols[i].name);
}

static int copy_file(const char *from, const char *to) {
  FILE *in = fopen(from, "rb");
  if (in == NULL) return 0;
  FILE *out = fopen(to, "wb");
  if (out == NULL) {
    fclose(in);
    return 0;
  }
  char buf[65536];
  size_t n;
  while ((n = fread(buf, 1, sizeof buf, in)) > 0) fwrite(buf, 1, n, out);
  fclose(in);
  fclose(out);
  return 1;
}

int main(int argc, char **argv) {
  if (argc < 4) return 2;
  FILE *f = fopen(argv[1], "rb");
  if (f == NULL) return 2;
  static uint8_t buf[1 << 16];
  size_t len = fread(buf, 1, sizeof buf, f);
  fclose(f);
  const char *store = getenv("M2_STORE");
  if (store == NULL) return 2;

  logos_runtime_config_t config = {LOGOS_RUNTIME_HOST_ABI_VERSION, sizeof config,
                                   LCN_RUNTIME_CONFIG_FORMAT_APP_V1, buf, len};
  logos_runtime_t *runtime = NULL;
  if (!ok("logos_runtime_create", logos_runtime_create(&config, &runtime))) return 1;
  for (int i = 3; i < argc; i++) {
    const logos_runtime_native_binding_t *b =
        strcmp(argv[i], "meter") == 0     ? &lcn_meter_module_static_binding
        : strcmp(argv[i], "greeter") == 0 ? &lcn_greeter_module_static_binding
                                          : NULL;
    if (b == NULL) return 2;
    show(argv[i], b);
    char what[256];
    snprintf(what, sizeof what, "logos_runtime_register_binding(\"%s\")", b->binding);
    if (!ok(what, logos_runtime_register_binding(runtime, b))) return 1;
  }
  int started = ok("logos_runtime_start", logos_runtime_start(runtime));
  if (started) {
    char path[4096];
    snprintf(path, sizeof path, "%s/runtime-state.cbor", store);
    printf("snapshot after start: %s\n", copy_file(path, argv[2]) ? "copied" : "none");
  }
  /* A failed start does not destroy the handle (RUNTIME l.3851): shut down either way. */
  if (!ok("logos_runtime_request_shutdown", logos_runtime_request_shutdown(runtime)))
    return 1;
  if (!ok("logos_runtime_wait_for_shutdown", logos_runtime_wait_for_shutdown(runtime)))
    return 1;
  if (!ok("logos_runtime_destroy", logos_runtime_destroy(runtime))) return 1;
  return started ? 0 : 3;
}
