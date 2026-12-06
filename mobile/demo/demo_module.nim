## demo_module.nim: confined Nim caller module for the M2.7 Android & iOS demo apps
## (mobile plan §4 M2.7, §5).
##
## Built with `lcn-gen kit --module:demo_module` and `lcn-gen calls` clients for
## storage_module, delivery_module, rln_module, and openmetrics_module. Realized
## `direct_static` like the four module libraries. The built-in reference orchestrator
## (`builtin_orchestrator: true`, G954) starts every instance; `demo_module` never calls
## `start_module`.
##
## Exports only its module ABI plus `lcn_demo_run(step, arg, out, outLen)` (allowed by name
## in the mobile audit).

{.push raises: [], gcsafe.}

import std/[atomics, monotimes, os, strutils, times]
import ./gen/demo_module_kit
import ./[demo_common, demo_storage, demo_delivery, demo_rln, demo_openmetrics]

type
  Demo = ref object
    services: ModuleServices

  Routes = object
    storage, delivery, rln, openmetrics: RouteHandle

var
  ready: Atomic[bool]
  rc: ptr LogosRuntimeControlBinding # set once at init before `ready`
  routeSet: RouteSet # set once at init before `ready`
  routes: Routes # used on host thread, one step at a time

proc initModule(_: type Demo, init: ModuleInit): Result[Demo, InvocationFailure] =
  let set = newRouteSet(init.services).valueOr:
    return err(error)
  rc = init.services.runtimeControl
  routeSet = set
  ready.store(true)
  ok(Demo(services: init.services))

proc destroyModule(m: Demo) =
  ready.store(false)
  discard routeSet.close()
  routes = Routes()
  deliveryReset()

exportDemoModule(Demo)

template openIfNil(field, opener: untyped): untyped =
  block:
    if routes.field.isNil:
      routes.field = ?opener(routeSet)
    routes.field

proc waitReady(module, instance: string): Result[string, string] =
  let t0 = getMonoTime()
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
      return ok(
        instance & " (" & module & ") ready after " &
          $(getMonoTime() - t0).inMilliseconds & " ms"
      )
    of LogosNSRuntimeControlStateKind.Error:
      var why = ""
      if st.failure.isSome:
        why.add " " & st.failure.get
      if st.reason.isSome:
        why.add " " & st.reason.get
      # After a SIGKILL / unclean end, Core restores previously-ready instances as
      # Error(host-terminated, "... without completing shutdown") until builtin_orchestrator
      # executes recover_module on its first pass. Keep polling until recovery finishes.
      if st.failure.isSome and st.failure.get == "host-terminated" and
          st.reason.isSome and "without completing shutdown" in st.reason.get:
        last = "Error(" & why.strip & ")"
        sleep(100)
      else:
        return err(instance & " (" & module & ") error:" & why)
    else:
      sleep(100)
  err(instance & " (" & module & ") not ready after 120 s, last " & last)

proc runStep(step: string, rawArg: string): Result[string, string] {.raises: [ValueError].} =
  if step != "wait-init" and not ready.load:
    return err("demo_module is not initialized")
  let args = rawArg.splitWhitespace()
  case step
  of "wait-init":
    if args.len != 1:
      return err("wait-init takes 1 argument")
    let seconds = parseInt(args[0])
    for _ in 0 ..< seconds * 10:
      if ready.load:
        return ok("demo_module initialized")
      sleep(100)
    err("demo_module not initialized after " & $seconds & " s")
  of "wait-ready":
    if args.len != 2:
      return err("wait-ready takes 2 arguments")
    waitReady(args[0], args[1])
  of "storage":
    if args.len != 0:
      return err("storage takes 0 arguments")
    storageRoundTrip(openIfNil(storage, storageRoute))
  of "storage-put-1m":
    let cidPath = rawArg.strip()
    if cidPath.len == 0:
      return err("storage-put-1m takes 1 argument")
    storagePut1m(openIfNil(storage, storageRoute), cidPath)
  of "storage-verify-1m":
    let cidPath = rawArg.strip()
    if cidPath.len == 0:
      return err("storage-verify-1m takes 1 argument")
    storageVerify1m(openIfNil(storage, storageRoute), cidPath)
  of "storage-connect":
    if args.len != 2:
      return err("storage-connect takes 2 arguments")
    storageConnect(openIfNil(storage, storageRoute), args[0], args[1])
  of "storage-fetch":
    if args.len != 1:
      return err("storage-fetch takes 1 argument")
    storageFetch(openIfNil(storage, storageRoute), args[0])
  of "storage-fetch-status":
    if args.len != 2:
      return err("storage-fetch-status takes 2 arguments")
    storageFetchStatus(openIfNil(storage, storageRoute), args[0], parseBiggestUInt(args[1]))
  of "storage-fetched-seed":
    if args.len != 4:
      return err("storage-fetched-seed takes 4 arguments: CID ID LEN SEED_HEX")
    storageFetchedSeed(
      openIfNil(storage, storageRoute),
      args[0],
      parseBiggestUInt(args[1]),
      parseInt(args[2]),
      args[3],
    )
  of "delivery-info":
    if args.len != 0:
      return err("delivery-info takes 0 arguments")
    deliveryInfo(openIfNil(delivery, deliveryRoute))
  of "delivery-subscribe":
    if args.len != 1:
      return err("delivery-subscribe takes 1 argument")
    deliverySubscribe(openIfNil(delivery, deliveryRoute), args[0])
  of "delivery-send":
    if args.len != 2:
      return err("delivery-send takes 2 arguments")
    deliverySend(openIfNil(delivery, deliveryRoute), args[0], args[1])
  of "delivery-clear":
    if args.len != 0:
      return err("delivery-clear takes 0 arguments")
    deliveryClearHeard()
  of "delivery-wait":
    if args.len == 2:
      deliveryWait(args[0], parseInt(args[1]))
    elif args.len == 3:
      deliveryWait(args[0], parseInt(args[1]), args[2])
    else:
      err("delivery-wait takes 2 or 3 arguments: TOPIC SECONDS [SUBSTR]")
  of "rln":
    if args.len != 0:
      return err("rln takes 0 arguments")
    rlnCheck(openIfNil(rln, rlnRoute))
  of "openmetrics":
    if args.len != 0:
      return err("openmetrics takes 0 arguments")
    openmetricsInfo(openIfNil(openmetrics, openmetricsRoute))
  else:
    err("unknown step " & step)

proc lcnDemoRun(
    step, arg: cstring, output: ptr UncheckedArray[char], outputLen: csize_t
): cint {.exportc: "lcn_demo_run", dynlib, cdecl, gcsafe, raises: [].} =
  kitEnter()
  let r =
    try:
      runStep($step, $arg)
    except ValueError as e:
      Result[string, string].err("bad argument: " & e.msg)
  let text = (if r.isOk: r.get else: r.error)
  if output != nil and outputLen > 0:
    let n = min(text.len, int(outputLen) - 1)
    for i in 0 ..< n:
      output[i] = text[i]
    output[n] = '\0'
  if r.isOk: 0 else: 1
