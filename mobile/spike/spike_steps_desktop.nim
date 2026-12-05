## spike_steps_desktop.nim: spike_module's steps on a desktop (mobile plan M2.2, §5 steps 2-5 and 8),
## over routes to the four desktop module libraries: storage, delivery, rln, openmetrics.

{.push raises: [], gcsafe.}

import std/strutils
import ./spike_common
import ./[spike_storage, spike_delivery, spike_rln, spike_openmetrics]

type Routes = object
  storage, delivery, rln, openmetrics: RouteHandle

var routes: Routes # only on the host's thread, one step at a time

const VariantArity* = [
  ("storage", 0), ("storage-connect", 2), ("storage-fetch", 1), ("storage-fetch-status", 2),
  ("storage-fetched", 3), ("delivery-info", 0), ("delivery-subscribe", 1), ("delivery-send", 2),
  ("delivery-wait", 2), ("delivery-heard", 2), ("rln", 0), ("openmetrics", 0),
]

template route(set, field, opener: untyped): untyped =
  block:
    if routes.field.isNil:
      routes.field = ?opener(set)
    routes.field

proc variantStep*(
    set: RouteSet, step: string, args: seq[string]
): Result[string, string] {.raises: [ValueError].} =
  case step
  of "storage":
    storageRoundTrip(route(set, storage, storageRoute))
  of "storage-connect":
    storageConnect(route(set, storage, storageRoute), args[0], args[1])
  of "storage-fetch":
    storageFetch(route(set, storage, storageRoute), args[0])
  of "storage-fetch-status":
    storageFetchStatus(route(set, storage, storageRoute), args[0], parseBiggestUInt(args[1]))
  of "storage-fetched":
    storageFetched(
      route(set, storage, storageRoute), args[0], parseBiggestUInt(args[1]), args[2]
    )
  of "delivery-info":
    deliveryInfo(route(set, delivery, deliveryRoute))
  of "delivery-subscribe":
    deliverySubscribe(route(set, delivery, deliveryRoute), args[0])
  of "delivery-send":
    deliverySend(route(set, delivery, deliveryRoute), args[0], args[1])
  of "delivery-wait":
    deliveryWait(args[0], parseInt(args[1]))
  of "delivery-heard":
    if deliveryHeard(args[0], args[1]): ok("heard") else: err("not heard")
  of "rln":
    rlnCheck(route(set, rln, rlnRoute))
  of "openmetrics":
    openmetricsInfo(route(set, openmetrics, openmetricsRoute))
  else:
    err("unknown step " & step)

proc variantReset*() =
  routes = Routes()
