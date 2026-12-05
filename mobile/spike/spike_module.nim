## spike_module: the caller of the M2.2 spike (mobile plan §5), a plain lcn-gen kit module
## with no contract of its own, realized `direct_static` like the module libraries it calls.
##
## It is the configuration's orchestration instance [IMPL]: the Runtime starts only that
## instance at `logos_runtime_start`, and a host written in C cannot register the reference
## orchestrator, which is registered from Nim (`orchestratorStaticSymbols`); the Host
## Embedding API's six functions have no call surface either (RUNTIME l.3971-3972). So this
## module starts the others through Runtime Control (`start_module`, then `get_readiness`
## until `ready`), and makes the calls of the steps over routes.
##
## The host drives it through one more export, `lcn_spike_run(step, arg, out, outLen)`:
## each step runs synchronously on the host's thread, writes one line of text to `out`,
## and returns 0 when it passed. Steps on every system:
##
## - `wait-init SECONDS`: until `_MODULE_init` has run;
## - `start MODULE INSTANCE`: start_module, then get_readiness until ready.
##
## On a desktop (spike_steps_desktop.nim), §5 steps 2-5 and 8:
##
## - `storage`: 1 MiB put and read back through storage_module's route;
## - `storage-connect PEER_ID ADDR`, `storage-fetch CID`, `storage-fetch-status CID ID`,
##   `storage-fetched CID ID FILE`: an object on the second node only, fetched over the
##   network into this node's store, then read back and compared with FILE;
## - `delivery-info`, `delivery-subscribe TOPIC`, `delivery-send TOPIC PAYLOAD`,
##   `delivery-wait TOPIC SECONDS`, `delivery-heard TOPIC PAYLOAD`;
## - `rln`: the keystore and `validate_proof` (`not_ready`);
## - `openmetrics`: get_info.
##
## On a phone (`-d:spikeMobile`, spike_examples.nim): `meter CHANNEL` (meter.read) and
## `greeter NAME` (greeter.greet).

{.push raises: [], gcsafe.}

import std/[atomics, monotimes, os, strutils, times]
import ./gen/spike_module_kit
import ./spike_common
when defined(spikeMobile):
  import ./spike_examples
else:
  import ./spike_steps_desktop

type Spike = ref object
  services: ModuleServices

var
  ready: Atomic[bool]
  rc: ptr LogosRuntimeControlBinding # set once, at init, before `ready`
  routeSet: RouteSet # likewise

proc initModule(_: type Spike, init: ModuleInit): Result[Spike, InvocationFailure] =
  let set = newRouteSet(init.services).valueOr:
    return err(error)
  rc = init.services.runtimeControl # plain pointers: no collected memory is shared
  routeSet = set
  ready.store(true)
  ok(Spike(services: init.services))

proc destroyModule(m: Spike) =
  ready.store(false)
  discard routeSet.close()
  variantReset()

exportSpikeModule(Spike)

proc startModule(module, instance: string): Result[string, string] =
  let t0 = getMonoTime()
  let r = call(
      rc,
      "start_module",
      LogosNSRuntimeControlStartModuleRequest(module: module, instance: Opt.some(instance)),
      LogosNSRuntimeControlStartModuleResponse,
    )
  let resp = r.valueOr:
    return err("start_module " & instance & ": " & $error)
  if resp.kind == LogosNSRuntimeControlStartModuleResponseKind.Map_error:
    return err("start_module " & instance & ": " & $resp.arm_Map_error.error.code.kind)
  var last = ""
  for _ in 0 ..< 1200: # 120 s
    let g = call(
        rc,
        "get_readiness",
        LogosNSRuntimeControlGetReadinessRequest(module: module, instance: Opt.some(instance)),
        LogosNSRuntimeControlGetReadinessResponse,
      )
    let st = g.valueOr:
      return err("get_readiness " & instance & ": " & $error)
    last = $st.state.kind
    case st.state.kind
    of LogosNSRuntimeControlStateKind.Ready:
      return ok(instance & " (" & module & ") ready after " &
        $(getMonoTime() - t0).inMilliseconds & " ms")
    of LogosNSRuntimeControlStateKind.Error:
      var why = ""
      if st.failure.isSome:
        why.add " " & st.failure.get
      if st.reason.isSome:
        why.add " " & st.reason.get
      return err(instance & " (" & module & ") error:" & why)
    else:
      sleep(100)
  err(instance & " (" & module & ") not ready after 120 s, last " & last)

const CoreArity = [("wait-init", 1), ("start", 2)]

proc runStep(step: string, args: seq[string]): Result[string, string] {.raises: [ValueError].} =
  var arity = -1
  for (name, n) in CoreArity:
    if name == step:
      arity = n
  for (name, n) in VariantArity:
    if name == step:
      arity = n
  if arity < 0:
    return err("unknown step " & step)
  if args.len != arity:
    return err(step & " takes " & $arity & " arguments, not " & $args.len)
  if step != "wait-init" and not ready.load:
    return err("spike_module is not initialized")
  case step
  of "wait-init":
    let seconds = parseInt(args[0])
    for _ in 0 ..< seconds * 10:
      if ready.load:
        return ok("spike_module initialized")
      sleep(100)
    err("spike_module not initialized after " & $seconds & " s")
  of "start":
    startModule(args[0], args[1])
  else:
    variantStep(routeSet, step, args)

proc lcnSpikeRun(
    step, arg: cstring, output: ptr UncheckedArray[char], outputLen: csize_t
): cint {.exportc: "lcn_spike_run", dynlib, cdecl, gcsafe, raises: [].} =
  kitEnter()
  let r =
    try:
      runStep($step, ($arg).splitWhitespace)
    except ValueError as e:
      Result[string, string].err("bad argument: " & e.msg)
  let text = (if r.isOk: r.get else: r.error)
  if output != nil and outputLen > 0:
    let n = min(text.len, int(outputLen) - 1)
    for i in 0 ..< n:
      output[i] = text[i]
    output[n] = '\0'
  if r.isOk: 0 else: 1
