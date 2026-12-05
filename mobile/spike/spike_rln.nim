## spike_rln.nim: §5 step 4 of the mobile plan through rln_module's typed calls. The
## configuration names no registry, so the keystore holds no membership and no root window
## is warm: `validate_proof` must answer `not_ready` (the contract: "`not_ready` while the
## root window is cold").
##
## The proof reaches that gate whole: a Groth16 proof of three points at infinity (arkworks'
## compressed form, the infinity flag 0x40 in each point's last byte), zero field values,
## and no `external_nullifier`, which the crate derives from the request's scope and epoch
## when `root` is present (rust-lib/src/lib.rs, `validate_proof_impl`). It parses and its
## epoch binding holds, so the next check is the root window.

{.push raises: [], gcsafe.}

import std/[strutils, times]
import ./[spike_common, spike_docs]
import ./gen/rln_module_calls

const
  DevnetRegistry = "logos:devnet:0000000000000000000000000000000000000000000000000000000000000001"
    ## lcn-node's devnet registry id (src/nodelib.nim), which the crate can read
  DevnetIdentifier = "6c6f676f732d6465766e65742d726c6e00000000000000000000000000000000"

proc failureText(f: RlnFailure): string =
  result = $f.class.kind & "/" & $f.kind.kind
  if f.message.isSome:
    result.add " (" & f.message.get & ")"

proc infinityProof(): string =
  let g1 = repeat("00", 31) & "40"
  let g2 = repeat("00", 63) & "40"
  let zero = repeat("00", 32)
  "{\"proof\":\"" & g1 & g2 & g1 & "\",\"root\":\"" & zero & "\",\"nullifier\":\"" & zero &
    "\",\"share_x\":\"" & zero & "\",\"share_y\":\"" & zero & "\"}"

proc rlnRoute*(set: RouteSet): Result[RouteHandle, string] =
  set.routeTo(rlnDoc, [])

proc rlnCheck*(h: RouteHandle): Result[string, string] =
  ## The keystore (opened at `_init`; its reply's secret, if any, is not shown), then
  ## validate_proof, which must fail `not_ready`.
  var keystore = ""
  let k = h.invoke(RlnUnlockKeystoreAutoRequest()).valueOr:
    return err("unlock_keystore_auto: " & describe(error))
  case k.kind
  of RlnUnlockKeystoreAutoResponseKind.Map_value:
    keystore =
      if "\"secret\"" in k.arm_Map_value.value:
        "a reply with a secret (not shown)"
      else:
        k.arm_Map_value.value
  of RlnUnlockKeystoreAutoResponseKind.Map_failure:
    keystore = "failure " & failureText(k.arm_Map_failure.failure)
  let now = $getTime().toUnix
  let v = h.invoke(
    RlnValidateProofRequest(
      registry_id: DevnetRegistry,
      rln_identifier_hex: DevnetIdentifier,
      signal_hex: "6d32322d7370696b65", # "m22-spike"
      timestamp: now,
      proof_json: infinityProof(),
    )
  ).valueOr:
    return err("validate_proof: " & describe(error))
  case v.kind
  of RlnValidateProofResponseKind.Map_value:
    err("keystore " & keystore & "; validate_proof answered a value, not not_ready: " &
      v.arm_Map_value.value)
  of RlnValidateProofResponseKind.Map_failure:
    let f = v.arm_Map_failure.failure
    if f.class.kind != RlnFailureClassKind.Not_ready:
      return err("keystore " & keystore & "; validate_proof failed " & failureText(f) &
        ", not not_ready")
    ok("keystore " & keystore & "; validate_proof: " & failureText(f))
