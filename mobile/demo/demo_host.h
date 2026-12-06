/* demo_host.h: shared C host engine for the Android and iOS M2.7 demo apps
 * (mobile plan §4 M2.7, §5; Fable rulings [F2], [F3], G340).
 *
 * Host rules enforced here:
 * - Redirect stderr to `<log_dir>/runtime-stderr.log` before `logos_runtime_create`.
 * - Ignore SIGPIPE (`SIG_IGN`) before `logos_runtime_create` [F3].
 * - On iOS (`__APPLE__`), raise soft `RLIMIT_NOFILE` before `logos_runtime_create`.
 * - Read `app-config.cbor` from read-only bytes supplied by the host (APK AAssetManager on
 *   Android; `Bundle.main` on iOS), never from a writable file.
 * - Allow at most ONE Runtime per process lifetime [F2].
 * - Clean shutdown runs `request_shutdown` -> `wait_for_shutdown` -> `logos_runtime_destroy`,
 *   flushes logs, and ends the process with `_exit(code)`, never `exit()` or return [F2].
 */

#ifndef LCN_M27_DEMO_HOST_H
#define LCN_M27_DEMO_HOST_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Initialize logging, host signal/fd rules, create and start the single Runtime from read-only
 * `config_bytes` (`config_len`), register all 5 direct_static bindings, and wait for all 5
 * instances (`demo`, `storage`, `delivery`, `rln`, `openmetrics`) to reach `running`.
 * Writes detailed transcript lines to `<log_dir>/demo.log` (and stderr to
 * `<log_dir>/runtime-stderr.log`).
 * Returns 0 on success (including equal G340 signal dispositions), non-zero on failure. */
int demo_host_start(const uint8_t *config_bytes, size_t config_len, const char *log_dir);

/* Run one named `demo_module` step synchronously on the calling thread.
 * Logs the result to the demo log, writes the result string into `out` (if non-NULL),
 * and returns 0 on PASS, non-zero on FAIL. */
int demo_host_step(const char *label, const char *step_name, const char *arg, char *out,
                   size_t out_len);

/* §5 step 5: query `openmetrics` via `demo_module` `openmetrics` step, then issue a plain
 * native TCP HTTP/1.0 `GET /metrics` request to `127.0.0.1:<port>`, retrying up to 15 s
 * until both `module="storage"` and `module="delivery"` appear. Returns 0 on PASS. */
int demo_host_check_openmetrics(char *out, size_t out_len);

/* §5 step 7 & G340: log process snapshot (open fds, threads, RLIMIT_NOFILE, resident memory
 * RSS KiB, and G340 signal dispositions vs before-create). Returns 0 if signals unchanged. */
int demo_host_snapshot(const char *label);

/* Append a formatted note line to the demo log and flush. */
void demo_host_log(const char *line);

/* Log directory entries under `endpoint_dir` (for Android G925 local-transport verification). */
void demo_host_list_endpoints(const char *when, const char *endpoint_dir);

/* Clean shutdown: `logos_runtime_request_shutdown` -> `logos_runtime_wait_for_shutdown` ->
 * `logos_runtime_destroy`, final snapshot, flush logs, then terminate the process via
 * `_exit(exit_code)` [F2]. Never returns. */
void demo_host_shutdown_and_exit(int exit_code) __attribute__((noreturn));

#ifdef __cplusplus
}
#endif

#endif
