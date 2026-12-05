## spike_common.nim: what spike_module's callers share (mobile plan M2.2). A route to one
## module's primary contract, opened through the instance's `RouteSet`, from the contract
## documents the build embeds (spike_docs.nim, spike_examples.nim): the root and the schema
## are computed here from the documents the modules ship, never typed in.

{.push raises: [], gcsafe.}

import results
import logos_sdk/kit/routes
import logos_sdk_common/cbor
import logos_sdk_common/iface/[accept, surface]

export results, routes

func describe*(f: InvocationFailure): string =
  result = $f.code
  if f.message.isSome:
    result.add ": " & f.message.get

proc routeTo*(
    set: RouteSet, primary: string, interfaces: openArray[string]
): Result[RouteHandle, string] =
  ## [SPEC RUNTIME §9.3] One route to the single provider of `primary`'s contract.
  let cs = acceptContractSet(primary, interfaces).valueOr:
    return err("the contract: " & error)
  let resp = schemaResponse(cs, cs.primary.root).valueOr:
    return err("the schema: " & error)
  var root: ContractRoot
  for i in 0 ..< root.len:
    root[i] = cs.primary.root[i]
  let opened = set.openRoute(root, encodeCbor(resp)).valueOr:
    return err("establish_route: " & describe(error))
  if opened.routes.len != 1:
    return err("establish_route: " & $opened.routes.len & " routes, one expected")
  let h = opened.routes[0].handle.valueOr:
    return err("materialize: " & describe(error))
  ok(h)
