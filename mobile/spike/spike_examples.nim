## spike_examples.nim: spike_module's steps on a phone (mobile plan M2.2, the emulator and the
## simulator): routes to the SDKs' example modules, M1.8's Rust `meter_module` and M1.7's C++
## `greeter_module`, each realized `direct_static` in the same process. The contracts are the
## documents those modules are built from, embedded by the build (`-d:spike…Cddl=PATH`):
## meter's is INTERFACE §3.9.1's example (common's `spec/mirrors/IFC/3.9.1.module.cddl`, whose
## description is the Rust SDK's `meter_module.lcnbd`), greeter's the C++ template's.

{.push raises: [], gcsafe.}

import std/strutils
import ./spike_common
import ./gen/[meter_module_calls, greeter_module_calls]

const
  spikeMeterCddl {.strdefine.} = ""
  spikeGreeterCddl {.strdefine.} = ""
  meterDoc = staticRead(spikeMeterCddl)
  greeterDoc = staticRead(spikeGreeterCddl)

type Routes = object
  meter, greeter: RouteHandle

var routes: Routes # only on the host's thread, one step at a time

const VariantArity* = [("meter", 1), ("greeter", 1)]

template route(set, field, doc: untyped): untyped =
  block:
    if routes.field.isNil:
      routes.field = ?set.routeTo(doc, [])
    routes.field

proc variantStep*(
    set: RouteSet, step: string, args: seq[string]
): Result[string, string] {.raises: [ValueError].} =
  case step
  of "meter":
    let channel = uint32(parseUInt(args[0]))
    let r = route(set, meter, meterDoc).invoke(MeterReadRequest(channel: channel)).valueOr:
      return err("meter.read: " & describe(error))
    var text = "meter.read channel " & $channel & ": label " & r.label & ", value " &
      $r.reading.value
    if r.reading.label.isSome:
      text.add ", reading label " & r.reading.label.get
    ok(text)
  of "greeter":
    let r = route(set, greeter, greeterDoc).invoke(GreeterGreetRequest(name: args[0])).valueOr:
      return err("greeter.greet: " & describe(error))
    ok("greeter.greet " & args[0] & ": " & r.greeting)
  else:
    err("unknown step " & step)

proc variantReset*() =
  routes = Routes()
