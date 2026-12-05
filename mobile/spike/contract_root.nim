## contract-root: the contract root of PRIMARY.cddl with its INTERFACE documents, as
## `acceptContractSet` computes it (INTERFACE §2), in hex; with `--commitment`, the
## `logos.schema_commitment` of that root (INTERFACE §5.1, common's `schemaCommitment`) as
## deterministic CBOR, in hex: what an app-config's `primary_contract` holds. The phone builds
## (mobile plan M2.2) take meter_module's and greeter_module's from it, so neither the root nor
## the commitment's pinned identifiers are typed by hand.
##
##   contract-root [--commitment] PRIMARY.cddl [INTERFACE.cddl...]

import std/[os, strutils]
import results
import logos_sdk_common/cbor
import logos_sdk_common/iface/[accept, surface]

proc hex(bytes: openArray[byte]): string =
  for b in bytes:
    result.add toHex(b, 2).toLowerAscii

proc main() =
  var a = commandLineParams()
  let commitment = a.len > 0 and a[0] == "--commitment"
  if commitment:
    a.delete(0)
  if a.len < 1:
    stderr.writeLine("usage: contract-root [--commitment] PRIMARY.cddl [INTERFACE.cddl...]")
    quit(2)
  var interfaces: seq[string]
  for p in a[1 .. ^1]:
    interfaces.add readFile(p)
  let set = acceptContractSet(readFile(a[0]), interfaces).valueOr:
    stderr.writeLine("contract-root: " & a[0] & ": " & error)
    quit(1)
  if commitment:
    echo hex(encodeCbor(schemaCommitment(set.primary.root)))
  else:
    echo hex(set.primary.root)

main()
