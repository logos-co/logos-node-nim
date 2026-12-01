## Self-contained blockchain devnet keystore helper (`lcn-keygen`).
##
## Runs `liblogos_blockchain_module.{so,dylib}`'s `_MODULE_init` / `_MODULE_destroy`
## once in a scratch directory so the library emits a fresh `keystore.yaml`, then
## splices the 7 published devnet keys from `standalone-node-config.yaml` and writes
## the resulting keystore with mode 0600. Zero dependency on `lbtest`.
##
## Usage:
##   lcn-keygen --lib=LIB --config-cddl=FILE --deployment=FILE \
##              --standalone-config=FILE --scratch=DIR --out=FILE

import std/[dynlib, os, parseopt, posix, strutils]
import results
import logos_sdk_common/abi/[checks, types]
import logos_sdk_common/contracts/rc_types
import logos_sdk_common/testing/kitruntime
import ./nodelib

proc noopPublish(
    userData: pointer,
    eventName: cstring,
    cborData: ptr UncheckedArray[uint8],
    cborDataLen: csize_t,
): CErrorCode {.cdecl, gcsafe, raises: [].} =
  CErrorCode(0)

proc standaloneKeys(standaloneCfgPath: string): seq[(string, string, string)] =
  ## Parses the 7 standalone devnet keys from `standalone-node-config.yaml`:
  ## `(title, keyId, taggedSecret)`.
  if not fileExists(standaloneCfgPath):
    die(standaloneCfgPath & " does not exist")
  let text = readFile(standaloneCfgPath)
  var keys: seq[(string, string)]
  var inKeys = false
  var named: seq[(string, string)]
  for raw in text.splitLines:
    let line = raw.strip
    if raw.startsWith("    keys:"):
      inKeys = true
      continue
    if inKeys:
      if raw.startsWith("      ") and ": !" in line:
        let at = line.find(": ")
        keys.add((line[0 ..< at], line[at + 2 .. ^1]))
        continue
      inKeys = false
    if line.startsWith("non_ephemeral_signing_key_id:"):
      named.add(("BlendSigning", line.split(": ")[1]))
    elif line.startsWith("secret_key_kms_id:"):
      named.add(("BlendZk", line.split(": ")[1]))
    elif line.startsWith("voucher_master_key_id:"):
      named.add(("VaucherMaster", line.split(": ")[1]))
  var funding: seq[string]
  for raw in text.splitLines:
    if raw.strip.startsWith("funding_pk:"):
      funding.add(raw.strip.split(": ")[1])
  if funding.len != 2:
    die(standaloneCfgPath & ": expected 2 funding_pk entries, found " & $funding.len)
  named.add(("LeaderFunding", funding[0]))
  named.add(("SdpFunding", funding[1]))
  var nodeKey = ""
  for raw in text.splitLines:
    if raw.strip.startsWith("node_key:"):
      nodeKey = raw.strip.split(": ")[1]
  for (id, secret) in keys:
    if secret == "!Ed25519 " & nodeKey:
      named.add(("NetworkSwarm", id))
  var used: seq[string]
  for (_, id) in named:
    used.add(id)
  for (id, secret) in keys:
    if id notin used and secret.startsWith("!Zk"):
      named.add(("Stake", id))
  for (title, id) in named:
    for (kid, secret) in keys:
      if kid == id:
        result.add((title, id, secret))
  if result.len != 7:
    die(standaloneCfgPath & ": expected 7 standalone keys, found " & $result.len)

proc spliceDevnetKeystore(generated, standaloneCfgPath: string): string =
  let keys = standaloneKeys(standaloneCfgPath)
  var section = ""
  var lines: seq[string]
  for raw in generated.splitLines:
    if raw.len > 0 and raw[0] != ' ':
      section = raw.strip
      lines.add(raw)
      continue
    let line = raw.strip
    let at = line.find(": ")
    if at > 0 and section in ["public_keys:", "secret_keys:"]:
      let title = line[0 ..< at]
      var replaced = false
      for (t, id, secret) in keys:
        if t == title:
          lines.add(
            "  " & title & ": " & (if section == "public_keys:": id else: secret)
          )
          replaced = true
      if replaced:
        continue
    lines.add(raw)
  lines.join("\n")

proc generateKeystore(
    libPath, configCddl, deploymentPath, standaloneCfgPath, scratchDir, outPath: string
) =
  let handle = loadLib(libPath)
  if handle == nil:
    die("dlopen failed for " & libPath)

  let initSym = handle.symAddr("logos_blockchain_module_MODULE_init")
  let destroySym = handle.symAddr("logos_blockchain_module_MODULE_destroy")
  if initSym == nil or destroySym == nil:
    die(libPath & ": missing logos_blockchain_module_MODULE_{init,destroy}")
  let initFn = cast[ModuleInitFn](initSym)
  let destroyFn = cast[ModuleDestroyFn](destroySym)

  var port = freePort()
  var blendPort = freePort()
  while blendPort == port:
    blendPort = freePort()

  let cfgVal = blockchainConfigCbor(deploymentPath, port, blendPort, logLevel = "warn")
  let cfgInput = encode(
    LogosNSModuleConfigurationConfigurationInput(
      schema_commitment: blockchainSchemaCommitment(configCddl),
      value: cfgVal,
      value_revision: 1'u64,
    )
  ).valueOr:
    die("blockchain configuration_input does not encode")

  createDir(scratchDir)
  let stateDir = scratchDir / "state"
  if dirExists(stateDir):
    removeDir(stateDir)
  createDir(stateDir)
  discard posix.chmod(cstring(stateDir), Mode(0o700))

  var stateDirBuf: array[4097, char]
  if stateDir.len >= stateDirBuf.len:
    die("scratch state directory path too long: " & stateDir)
  zeroMem(addr stateDirBuf[0], stateDirBuf.len)
  for i, ch in stateDir:
    stateDirBuf[i] = ch

  var initIn = input(
    publish = false,
    stateDir = cast[cstring](addr stateDirBuf[0]),
    configuration = cfgInput,
  )
  var publishCookie: byte
  initIn.publish = noopPublish
  initIn.publishUserData = addr publishCookie

  var ctx: ptr LogosModuleContext = nil
  let res = initFn(addr initIn, addr ctx)
  let checked = checkOutcome(res, contextShape(ctx))
  if checked.isErr:
    let msg = if res.message != nil: $res.message else: $checked.error
    die("blockchain_module _MODULE_init failed: " & msg)
  destroyFn(ctx)

  let ksPath = stateDir / "keystore.yaml"
  if not fileExists(ksPath):
    die("blockchain_module did not emit " & ksPath)
  let spliced = spliceDevnetKeystore(readFile(ksPath), standaloneCfgPath)
  writeMode(outPath, spliced, 0o600)
  echo "devnet keystore: ", outPath

proc main() =
  dieName = "lcn-keygen"
  var opts: seq[(string, string)]
  for kind, key, val in getopt():
    case kind
    of cmdLongOption, cmdShortOption:
      opts.add((key, val))
    of cmdArgument:
      die("unexpected argument: " & key)
    of cmdEnd:
      discard

  proc opt(name: string, fallback = ""): string =
    for (k, v) in opts:
      if k == name:
        return v
    if fallback.len > 0:
      return fallback
    die("--" & name & "=VALUE is required")

  let scratch = opt("scratch", getEnv("LBM_SCRATCH"))
  generateKeystore(
    libPath = opt("lib"),
    configCddl = opt("config-cddl"),
    deploymentPath = opt("deployment"),
    standaloneCfgPath = opt("standalone-config"),
    scratchDir = scratch,
    outPath = opt("out"),
  )

main()
