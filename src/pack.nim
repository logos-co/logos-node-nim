## lcn-pack: package producer (`pack-all`) and packaged-node daemon-config helper
## for Logos Core Testnet v0.4 (`lcn-pkg pack`, loopback Storage seeder, and
## `logos_package_manager`).
##
## Subcommands:
##   lcn-pack pack-all (--key FILE --kid KID --out DIR | --stage-only DIR)
##                     [--version 0.5.0] [--modules all|csv]
##                     [--platform OS/ARCH[/ABI]] [--log-level LEVEL]
##   lcn-pack stage-module --module <lez_rln|rln|delivery> --package NAME --version VER
##                         --out-dir DIR [--log-level LEVEL]
##   lcn-pack seeder-config --import-root DIR --out FILE
##   lcn-pack node-config --bootstrap-spr SPR --catalog-locator HEX --catalog-digest HEX
##                        --out FILE [--runtime-id ID] [--allow-runtime-pins]
##                        [--lez-instance NAME] [--lez-version VER] [--lez-state STATE]
##                        [--transfer-from OLD_INST] [--no-lez]
##   lcn-pack runtime-id --session-dir DIR

import std/[os, osproc, posix, strutils]
import results
import logos_sdk_common/base/hex
import logos_sdk_common/cbor
import logos_sdk_common/contracts/rc_types
import logos_sdk_common/pins
import logos_daemon/[config, daemon_config_types, session, sessioninit]
from logos_core/authority/scopes import sortSet
from logos_core/permissions import HostAmbient, HostAmbientConstraints
import ./nodelib

dieName = "lcn-pack"

const
  DefaultPackageVersion = "0.5.0"
  DefaultPackReason = "Logos Testnet v0.4 node module"
  AllPackModules = [
    "lez_rln",
    "rln",
    "membership_alloc",
    "delivery",
    "blockchain",
    "openmetrics",
    "chat",
    "membership_allocation",
    "lez_core",
    "lez_indexer",
  ]

proc envPath(name: string): string =
  let v = getEnv(name)
  if v.len == 0:
    die("missing environment variable " & name)
  v

proc writeBytesFile(path: string, bytes: openArray[byte]) =
  let dir = path.parentDir
  if dir.len > 0:
    createDir(dir)
  var s = newString(bytes.len)
  if bytes.len > 0:
    copyMem(addr s[0], unsafeAddr bytes[0], bytes.len)
  writeFile(path, s)

func commitmentCbor(root: seq[byte]): CborValue =
  cborMap(
    (cbor"commitment_model", cbor(CommitmentModelId)),
    (cbor"schema_root", cbor(root)),
    (cbor"hash_profile", cbor(HashProfileId)),
    (cbor"hash_suite", cbor(HashSuiteId)),
  )

func hostOs(): string =
  when defined(macosx):
    "darwin"
  else:
    "linux"

func hostArch(): string =
  when defined(arm64):
    "aarch64"
  else:
    "x86_64"

proc parseFlags(args: seq[string]): (seq[string], seq[(string, string)], seq[string]) =
  var
    pos: seq[string]
    opts: seq[(string, string)]
    flags: seq[string]
    i = 0
  while i < args.len:
    let a = args[i]
    if a in ["--allow-runtime-pins", "--no-lez", "--help", "-h"]:
      flags.add(a)
      inc i
    elif a.startsWith("--"):
      let eq = a.find('=')
      let colon = a.find(':')
      if eq > 0 and (colon < 0 or eq < colon):
        opts.add((a[2 ..< eq], a[eq + 1 .. ^1]))
        inc i
      elif colon > 0:
        opts.add((a[2 ..< colon], a[colon + 1 .. ^1]))
        inc i
      else:
        if i + 1 >= args.len:
          die("missing value for " & a)
        opts.add((a[2 .. ^1], args[i + 1]))
        i += 2
    else:
      pos.add(a)
      inc i
  (pos, opts, flags)

proc getOpt(opts: seq[(string, string)], name: string, default = ""): string =
  for (k, v) in opts:
    if k == name:
      return v
  default

proc reqOpt(opts: seq[(string, string)], name: string): string =
  result = getOpt(opts, name)
  if result.len == 0:
    die("missing required option --" & name)

proc decodeHexBytes(name, h: string): seq[byte] =
  hex.fromHex(h.strip).valueOr:
    die("invalid hex for --" & name & ": " & error)

proc normalizeModuleKey(raw: string): string =
  case raw.strip.toLowerAscii
  of "lez_rln", "lez-rln", "lez_rln_module", "logos.lez_rln":
    "lez_rln"
  of "rln", "rln_module", "logos.rln":
    "rln"
  of "membership_alloc", "membership-alloc", "membership_allocation_client",
      "membership-allocation-client", "membership_allocation_client_module",
      "logos.membership_alloc", "logos.membership_allocation_client":
    "membership_alloc"
  of "delivery", "delivery_module", "logos.delivery":
    "delivery"
  of "blockchain", "blockchain_module", "logos.blockchain":
    "blockchain"
  of "openmetrics", "openmetrics_module", "logos.openmetrics":
    "openmetrics"
  of "chat", "chat_module", "logos.chat":
    "chat"
  of "membership_allocation", "membership-allocation", "membership_allocation_module",
      "logos.membership_allocation":
    "membership_allocation"
  of "lez_core", "lez-core", "logos.lez_core":
    "lez_core"
  of "lez_indexer", "lez-indexer", "lez_indexer_module", "logos.lez_indexer":
    "lez_indexer"
  else:
    die(
      "unknown module '" & raw &
        "' (expected all or csv of: lez_rln, rln, membership_alloc, delivery, blockchain, openmetrics, chat, membership_allocation, lez_core, lez_indexer)"
    )

proc parseSelectedModules(spec: string): seq[string] =
  let trimmed = spec.strip
  if trimmed.len == 0 or trimmed.toLowerAscii == "all":
    return @AllPackModules
  for part in trimmed.split(','):
    let p = part.strip
    if p.len == 0:
      continue
    let key = normalizeModuleKey(p)
    if key notin result:
      result.add(key)
  if result.len == 0:
    die("--modules selected no modules")

proc runLcnPkg(lcnPkgBin: string, args: seq[string]) =
  let p = startProcess(lcnPkgBin, args = args, options = {poParentStreams})
  let rc = p.waitForExit()
  p.close()
  if rc != 0:
    die("lcn-pkg failed (exit " & $rc & "): " & lcnPkgBin & " " & args.join(" "))

proc cmdPackAll(opts: seq[(string, string)]) =
  ## Packages all 10 non-Storage Logos Core modules (or a `--modules` subset)
  ## using `lcn-pkg pack` from `logos-core-nim`.
  let
    keyPath = getOpt(opts, "key")
    kid = getOpt(opts, "kid")
    outDir = getOpt(opts, "out")
    stageOnlyDir = getOpt(opts, "stage-only")
    pkgVer = getOpt(opts, "version", DefaultPackageVersion)
    modulesSpec = getOpt(opts, "modules", "all")
    platform = getOpt(opts, "platform")
    logLevel = getOpt(opts, "log-level", "info")
    lcnPkgBin = envPath("LCN_NODE_PKG_BIN")
    metricsSourceCddl = envPath("LCN_NODE_METRICS_SOURCE_CDDL")

  let staging = stageOnlyDir.len > 0
  if staging:
    if keyPath.len > 0 or kid.len > 0 or outDir.len > 0:
      die("--stage-only cannot be combined with --key, --kid, or --out")
    createDir(stageOnlyDir)
  else:
    if keyPath.len == 0 or kid.len == 0 or outDir.len == 0:
      die(
        "pack-all requires either (--key FILE --kid KID --out DIR) or (--stage-only DIR)"
      )
    if not fileExists(keyPath):
      die("--key file does not exist: " & keyPath)
    createDir(outDir)

  let selected = parseSelectedModules(modulesSpec)
  let tmpBase = getTempDir() / ("lcn-pack-all-" & $getpid())
  createDir(tmpBase)
  defer:
    try:
      removeDir(tmpBase)
    except CatchableError:
      discard

  for key in selected:
    var
      pkgName, modName, binaryPath, contractPath, cfgDeclPath, cfgDefaultPath: string
      implementsPaths: seq[string] = @[]

    case key
    of "lez_rln":
      let pkgDir = envPath("LCN_NODE_LEZ_RLN_MODULE")
      pkgName = "logos.lez_rln"
      modName = LezRlnModule
      binaryPath = libPath(pkgDir, "logos_lez_rln_module")
      contractPath = pkgDir / "lez_rln_module.cddl"
      cfgDeclPath = pkgDir / "configuration-declaration.cbor"
      cfgDefaultPath = tmpBase / "lez_rln-default.cbor"
      writeBytesFile(cfgDefaultPath, lezRlnConfigCbor(logLevel))
    of "rln":
      let pkgDir = envPath("LCN_NODE_RLN_MODULE")
      pkgName = "logos.rln"
      modName = RlnModule
      binaryPath = libPath(pkgDir, "logos_rln_module")
      contractPath = pkgDir / "rln_module.cddl"
      cfgDeclPath = pkgDir / "configuration-declaration.cbor"
      cfgDefaultPath = tmpBase / "rln-default.cbor"
      writeBytesFile(cfgDefaultPath, rlnConfigCbor())
    of "membership_alloc":
      let pkgDir = envPath("LCN_NODE_MEMBERSHIP_ALLOC_MODULE")
      pkgName = "logos.membership_alloc"
      modName = MembershipAllocModule
      binaryPath = libPath(pkgDir, "logos_membership_allocation_client_module")
      contractPath = pkgDir / "membership_allocation_client_module.cddl"
      cfgDeclPath = pkgDir / "configuration-declaration.cbor"
      cfgDefaultPath = tmpBase / "membership_alloc-default.cbor"
      writeBytesFile(cfgDefaultPath, membershipAllocConfigCbor(logLevel))
    of "delivery":
      let pkgDir = envPath("LCN_NODE_DELIVERY_MODULE")
      pkgName = "logos.delivery"
      modName = DeliveryModule
      binaryPath = libPath(pkgDir, "logos_delivery_module")
      contractPath = pkgDir / "delivery_module.cddl"
      implementsPaths.add(metricsSourceCddl)
      cfgDeclPath = pkgDir / "configuration-declaration.cbor"
      cfgDefaultPath = tmpBase / "delivery-default.cbor"
      writeBytesFile(cfgDefaultPath, deliveryStandaloneConfigCbor())
    of "blockchain":
      let pkgDir = envPath("LCN_NODE_BLOCKCHAIN_MODULE")
      let bcShare = pkgDir / "share" / "logos-blockchain-module"
      pkgName = "logos.blockchain"
      modName = BlockchainModule
      binaryPath = libPath(pkgDir, "logos_blockchain_module")
      # blockchain_module.lcnbd embeds v4 primary + extends v1, v2 and v3 + implements lcn.metrics_source
      # and the module's two public interfaces.
      contractPath = bcShare / "blockchain_module.lcnbd"
      cfgDeclPath = tmpBase / "blockchain-config-declaration.cbor"
      writeBytesFile(cfgDeclPath, blockchainDeclaration(bcShare / "blockchain_config.cddl"))
      cfgDefaultPath = tmpBase / "blockchain-default.cbor"
      writeBytesFile(
        cfgDefaultPath,
        blockchainConfigCbor(
          "", TestnetBlockchainPort, TestnetBlendPort, logLevel = logLevel, network = npDevnet
        ),
      )
    of "openmetrics":
      let pkgDir = envPath("LCN_NODE_OPENMETRICS_MODULE")
      pkgName = "logos.openmetrics"
      modName = OpenmetricsModule
      binaryPath = libPath(pkgDir, "logos_openmetrics_module")
      contractPath = pkgDir / "openmetrics_module.cddl"
      cfgDeclPath = pkgDir / "configuration-declaration.cbor"
      cfgDefaultPath = tmpBase / "openmetrics-default.cbor"
      writeBytesFile(
        cfgDefaultPath, openmetricsConfigCbor(TestnetMetricsPort, withTargets = false)
      )
    of "chat":
      let pkgDir = envPath("LCN_NODE_CHAT_MODULE")
      pkgName = "logos.chat"
      modName = ChatModule
      binaryPath = libPath(pkgDir, "chat_module")
      contractPath = pkgDir / "chat_module.lcnbd"
      cfgDeclPath = pkgDir / "configuration-declaration.cbor"
      cfgDefaultPath = tmpBase / "chat-default.cbor"
      writeBytesFile(cfgDefaultPath, chatConfigCbor(logLevel))
    of "membership_allocation":
      let pkgDir = envPath("LCN_NODE_MEMBERSHIP_ALLOCATION_MODULE")
      pkgName = "logos.membership_allocation"
      modName = MembershipAllocationModule
      binaryPath = libPath(pkgDir, "logos_membership_allocation_module")
      contractPath = pkgDir / "membership_allocation_module.lcnbd"
      cfgDeclPath = pkgDir / "configuration-declaration.cbor"
      cfgDefaultPath = tmpBase / "membership_allocation-default.cbor"
      writeBytesFile(cfgDefaultPath, membershipAllocationConfigCbor(logLevel))
    of "lez_core":
      let pkgDir = envPath("LCN_NODE_LEZ_CORE_MODULE")
      pkgName = "logos.lez_core"
      modName = LezCoreModule
      binaryPath = libPath(pkgDir, "lez_core")
      contractPath = pkgDir / "lez_core.lcnbd"
      cfgDeclPath = ""
      cfgDefaultPath = ""
    of "lez_indexer":
      let pkgDir = envPath("LCN_NODE_LEZ_INDEXER_MODULE")
      pkgName = "logos.lez_indexer"
      modName = LezIndexerModule
      binaryPath = libPath(pkgDir, "logos_lez_indexer_module")
      contractPath = pkgDir / "lez_indexer_module.lcnbd"
      cfgDeclPath = ""
      cfgDefaultPath = ""
    else:
      die("internal error: unhandled module " & key)

    var args = @[
      "pack",
      "--package:" & pkgName,
      "--version:" & pkgVer,
      "--module:" & modName,
      "--binary:" & binaryPath,
      "--contract:" & contractPath,
      "--permission:host-ambient",
      "--reason:" & DefaultPackReason,
    ]
    if cfgDeclPath.len > 0:
      args.add("--config-decl:" & cfgDeclPath)
      if cfgDefaultPath.len > 0:
        args.add("--config-default:" & cfgDefaultPath)
    for imp in implementsPaths:
      args.add("--implements:" & imp)
    if platform.len > 0:
      args.add("--platform:" & platform)
    if staging:
      args.add("--stage-only:" & (stageOnlyDir / (pkgName & "-" & pkgVer)))
    else:
      args.add("--kid:" & kid)
      args.add("--key:" & keyPath)
      args.add("--out:" & (outDir / (pkgName & "-" & pkgVer & ".lgx")))

    runLcnPkg(lcnPkgBin, args)

proc cmdStageModule(opts: seq[(string, string)]) =
  let
    which = reqOpt(opts, "module")
    pkgName = reqOpt(opts, "package")
    pkgVer = reqOpt(opts, "version")
    outDir = reqOpt(opts, "out-dir")
    logLevel = getOpt(opts, "log-level", "info")
    metricsCddl = envPath("LCN_NODE_METRICS_SOURCE_CDDL")

  var
    modName, libBase, pkgDir, cddlFile: string
    defaultCfg: seq[byte]
    ifaceDocs: seq[string] = @[]
    implementsRoots: seq[seq[byte]] = @[]
  case which
  of "lez_rln":
    modName = LezRlnModule
    libBase = "logos_lez_rln_module"
    pkgDir = envPath("LCN_NODE_LEZ_RLN_MODULE")
    cddlFile = pkgDir / "lez_rln_module.cddl"
    defaultCfg = lezRlnConfigCbor(logLevel)
  of "rln":
    modName = RlnModule
    libBase = "logos_rln_module"
    pkgDir = envPath("LCN_NODE_RLN_MODULE")
    cddlFile = pkgDir / "rln_module.cddl"
    defaultCfg = rlnConfigCbor()
  of "delivery":
    modName = DeliveryModule
    libBase = "logos_delivery_module"
    pkgDir = envPath("LCN_NODE_DELIVERY_MODULE")
    cddlFile = pkgDir / "delivery_module.cddl"
    defaultCfg = deliveryStandaloneConfigCbor()
    ifaceDocs.add(readFile(metricsCddl))
    implementsRoots.add(rootOf(metricsCddl))
  else:
    die("unsupported --module '" & which & "' (expected lez_rln, rln, or delivery)")

  let
    primaryRoot = rootOf(cddlFile, ifaceDocs)
    declBytes = readBytes(pkgDir / "configuration-declaration.cbor")
    decl = LogosNSModuleConfigurationConfigurationDeclaration.decode(declBytes).valueOr:
      die(pkgDir / "configuration-declaration.cbor: decode failed: " & error)
    srcLib = libPath(pkgDir, libBase)
    osName = hostOs()
    archName = hostArch()
    vid = osName & "-" & archName
    libRel = "lib/" & (DynlibFormat % libBase)
    schemaRel = "config/schema.cddl"
    defaultRel = "config/default.cbor"
    vDir = outDir / "variants" / vid

  if not fileExists(srcLib):
    die(srcLib & " does not exist")

  createDir(vDir / "lib")
  createDir(vDir / "config")
  # Copy regular file bytes (never symlinks; PM §7.1 refuses symlinks in LGX).
  copyFile(srcLib, vDir / libRel)
  writeFile(vDir / schemaRel, decl.schema.document)
  writeBytesFile(vDir / defaultRel, defaultCfg)

  var cfgEntries = @[
    (cbor"schema_artifact", cbor"config-schema"),
    (cbor"root", cbor(decl.schema.root)),
    (cbor"schema_commitment", commitmentCbor(decl.schema.schema_commitment.schema_root)),
    (cbor"default_artifact", cbor"config-default"),
  ]
  if decl.schema.live_reconfiguration.get(false):
    cfgEntries.add((cbor"live_reconfiguration", cbor(true)))

  var modEntries = @[
    (cbor"module", cbor(modName)),
    (cbor"artifact", cbor(modName)),
    (cbor"primary_contract", commitmentCbor(primaryRoot)),
    (
      cbor"requested_permissions",
      cborArray(
        cborMap(
          (cbor"permission", cbor(HostAmbient)),
          (cbor"constraints", cbor(HostAmbientConstraints)),
          (cbor"reason", cbor"packaged lcn-node module"),
        )
      ),
    ),
    (cbor"configuration", cborMap(cfgEntries)),
  ]
  if implementsRoots.len > 0:
    var impItems: seq[CborValue] = @[]
    for r in implementsRoots:
      impItems.add(commitmentCbor(r))
    modEntries.add((cbor"implements", CborValue(kind: ckArray, items: impItems)))
  let modEntry = cborMap(modEntries)

  let variantEntry = cborMap(
    (cbor"id", cbor(vid)),
    (
      cbor"platform",
      cborMap((cbor"os", cbor(osName)), (cbor"architecture", cbor(archName))),
    ),
    (
      cbor"artifacts",
      cborArray(
        cborMap(
          (cbor"id", cbor(modName)),
          (cbor"kind", cbor"module-binary"),
          (cbor"path", cbor(libRel)),
        ),
        cborMap(
          (cbor"id", cbor"config-schema"),
          (cbor"kind", cbor"schema"),
          (cbor"path", cbor(schemaRel)),
        ),
        cborMap(
          (cbor"id", cbor"config-default"),
          (cbor"kind", cbor"data"),
          (cbor"path", cbor(defaultRel)),
        ),
      ),
    ),
  )

  let manifestVal = cborMap(
    (cbor"package", cbor(pkgName)),
    (cbor"version", cbor(pkgVer)),
    (cbor"modules", cborArray(modEntry)),
    (cbor"variants", cborArray(variantEntry)),
  )

  createDir(outDir)
  writeFile(outDir / "manifest.edn", toDiag(manifestVal) & "\n")
  echo outDir / "manifest.edn"

proc storageModuleRecord(
    storagePkg, storageFetchCddl, metricsSourceCddl: string,
    bootstrap: openArray[string] = [],
    importRoots: openArray[string] = [],
): (LcnAppModule, seq[byte], seq[byte], seq[byte]) =
  let
    fetchDoc = readFile(storageFetchCddl)
    metricsDoc = readFile(metricsSourceCddl)
    storagePrimary = rootOf(storagePkg / "storage_module.cddl", [fetchDoc, metricsDoc])
    storageFetch = rootOf(storageFetchCddl)
    metricsSource = rootOf(metricsSourceCddl)
    storageDecl = readBytes(storagePkg / "configuration-declaration.cbor")
    storageLib = libPath(storagePkg, "logos_storage_module")
    storageArt = artifact(StorageModule, storageLib)
  var imps = @[commitment(storageFetch), commitment(metricsSource)]
  if cmpBytes(imps[0].schema_root, imps[1].schema_root) > 0:
    swap(imps[0], imps[1])
  let rec = LcnAppModule(
    instance: StorageInstance,
    module: StorageModule,
    implementation: hosted(storageArt),
    primary_contract: Opt.some(commitment(storagePrimary)),
    implements: Opt.some(imps),
    configuration: Opt.some(storageDecl),
    provisioned_configuration: Opt.some(storageConfigCbor(bootstrap, importRoots)),
    state_assignment: Opt.some(StorageInstance),
  )
  (rec, storagePrimary, storageFetch, metricsSource)

proc storageStopPreparation(): LcnDcPreparation =
  LcnDcPreparation(
    instance: Opt.some(StorageInstance),
    `method`: "stop",
    deadline_ms: uint32(PrepareDeadlineMs),
    undo: Opt.some(
      LcnDcPreparationUndo(`method`: "start", deadline_ms: uint32(PrepareDeadlineMs))
    ),
  )

proc cmdSeederConfig(opts: seq[(string, string)]) =
  let
    importRoot = reqOpt(opts, "import-root")
    outFile = reqOpt(opts, "out")
    moduleHost = envPath("LCN_NODE_MODULE_HOST")
    storagePkg = envPath("LCN_NODE_STORAGE_MODULE")
    fetchCddl = envPath("LCN_NODE_STORAGE_FETCH_CDDL")
    metricsCddl = envPath("LCN_NODE_METRICS_SOURCE_CDDL")

  let (storageRec, storagePrimary, storageFetch, metricsSource) =
    storageModuleRecord(storagePkg, fetchCddl, metricsCddl, importRoots = [importRoot])

  var dc = defaultDaemonConfig("assigned-by-init")
  dc.runtime.stop_deadline_ms = Opt.some(uint32(StopDeadlineMs))
  dc.runtime.shutdown_grace_ms = Opt.some(uint32(ShutdownGraceMs))
  dc.runtime.module_host = Opt.some(moduleHost)
  dc.transport =
    Opt.some(LcnAppTransport(write_stall_timeout_ms: Opt.some(uint32(WriteStallMs))))
  dc.modules = Opt.some(@[storageRec])

  let ambient =
    @[LcnAppPermissionSetting(permission: HostAmbient, constraints: HostAmbientConstraints)]
  dc.permissions = Opt.some(
    LcnDcPermissions(
      initial: Opt.some(@[LcnAppInitialSettings(module: StorageModule, permissions: ambient)])
    )
  )

  type A = LcnApActionKind
  var rules = @[
    allowRule(
      nodelib.CliInstance,
      [
        providerScope(storagePrimary, [A.Discover]),
        providerScope(
          storagePrimary,
          [A.Call, A.Establish_route, A.Renew_route, A.Subscribe_event],
          StorageInstance,
        ),
        providerScope(storageFetch, [A.Discover]),
        providerScope(
          storageFetch,
          [A.Call, A.Establish_route, A.Renew_route, A.Subscribe_event],
          StorageInstance,
        ),
        providerScope(metricsSource, [A.Discover]),
        providerScope(
          metricsSource, [A.Call, A.Establish_route, A.Renew_route], StorageInstance
        ),
      ],
    ),
    allowRule(
      StorageInstance,
      [
        providerScope(storagePrimary, [A.Publish_event]),
        providerScope(storageFetch, [A.Publish_event]),
      ],
    ),
  ]
  sortSet(rules)
  dc.policy.arm_Capability_authority.rules = rules

  dc.orchestration = Opt.some(
    LcnDcOrchestration(
      start: Opt.some(@[StorageInstance]),
      preparations: Opt.some(@[storageStopPreparation()]),
      prepare_grace_ms: Opt.some(uint32(PrepareGraceMs)),
    )
  )

  let bytes = encode(dc).valueOr:
    die("seeder daemon-config failed to encode")
  writeBytesFile(outFile, bytes)
  echo outFile

proc cmdNodeConfig(opts: seq[(string, string)], flags: seq[string]) =
  let
    bootstrapSpr = reqOpt(opts, "bootstrap-spr")
    catLocator = decodeHexBytes("catalog-locator", reqOpt(opts, "catalog-locator"))
    catDigest = decodeHexBytes("catalog-digest", reqOpt(opts, "catalog-digest"))
    outFile = reqOpt(opts, "out")
    runtimeId = getOpt(opts, "runtime-id", "assigned-by-init")
    allowPins = "--allow-runtime-pins" in flags
    noLez = "--no-lez" in flags
    lezInst = getOpt(opts, "lez-instance", LezRlnInstance)
    lezVer = getOpt(opts, "lez-version", DefaultPackageVersion)
    lezState = getOpt(opts, "lez-state", lezInst)
    transferFrom = getOpt(opts, "transfer-from", "")
    moduleHost = envPath("LCN_NODE_MODULE_HOST")
    storagePkg = envPath("LCN_NODE_STORAGE_MODULE")
    lezPkg = envPath("LCN_NODE_LEZ_RLN_MODULE")
    fetchCddl = envPath("LCN_NODE_STORAGE_FETCH_CDDL")
    metricsCddl = envPath("LCN_NODE_METRICS_SOURCE_CDDL")

  if catDigest.len != 32:
    die("--catalog-digest must be 32 bytes (64 hex digits)")

  let (storageRec, storagePrimary, storageFetch, metricsSource) =
    storageModuleRecord(storagePkg, fetchCddl, metricsCddl, bootstrap = [bootstrapSpr])
  let lezPrimary = rootOf(lezPkg / "lez_rln_module.cddl")

  var dc = defaultDaemonConfig(runtimeId)
  dc.runtime.stop_deadline_ms = Opt.some(uint32(StopDeadlineMs))
  dc.runtime.shutdown_grace_ms = Opt.some(uint32(ShutdownGraceMs))
  dc.runtime.module_host = Opt.some(moduleHost)
  dc.transport =
    Opt.some(LcnAppTransport(write_stall_timeout_ms: Opt.some(uint32(WriteStallMs))))

  var modules = @[storageRec]
  var starts: seq[string]
  if not noLez:
    # Configured package-backed module (Step 5-8 D1 form (a)).
    # Listed BEFORE storage in orchestration.start to verify compose's PM-first ordering
    # and that PM does not block on storage.
    modules.add(
      LcnAppModule(
        instance: lezInst,
        module: LezRlnModule,
        implementation: LcnAppImplementation(
          kind: LcnAppImplementationKind.Process_package,
          arm_Process_package: LcnAppImplementationARProcessPackageMap(
            package: LcnAppPackagePin(package: "logos.lez_rln", version: lezVer)
          ),
        ),
        state_assignment: Opt.some(lezState),
      )
    )
    starts.add(lezInst)
  starts.add(StorageInstance)
  dc.modules = Opt.some(modules)

  if transferFrom.len > 0:
    if noLez:
      die("--transfer-from cannot be combined with --no-lez")
    dc.state_transfers = Opt.some(
      @[
        LcnAppStateTransfer(
          `from`: transferFrom,
          to: lezInst,
          mode: LcnAppStateTransferModeChoice(kind: LcnAppStateTransferModeChoiceKind.Move),
        )
      ]
    )

  # Provisioned Package Manager (never package-backed; uses logosd's companion library).
  dc.package_manager = Opt.some(
    LcnDcPackageManager(
      state: "pm",
      storage: @[LcnPmBinding(binding: "main", instance: StorageInstance)],
      catalog: LcnPmCatalogRef(storage: "main", `object`: catLocator, digest: catDigest),
      allow_runtime_pins: (if allowPins: Opt.some(true) else: Opt.none(bool)),
    )
  )

  let ambient =
    @[LcnAppPermissionSetting(permission: HostAmbient, constraints: HostAmbientConstraints)]
  dc.permissions = Opt.some(
    LcnDcPermissions(
      initial: Opt.some(@[LcnAppInitialSettings(module: StorageModule, permissions: ambient)])
    )
  )

  # Capability Authority policy:
  # - lcn_call -> storage, with a scope for each interface (+ lez_rln when configured)
  # - NO rules for package_manager (logosd S9-S14 cover it)
  # - NO rules for rln_module or delivery_module (Option 2 auto-grants cover runtime --package)
  # - NO manual rule for orchestrator (logosd preparationGrants covers implements/extends)
  type A = LcnApActionKind
  var cliScopes = @[
    providerScope(storagePrimary, [A.Discover]),
    providerScope(
      storagePrimary,
      [A.Call, A.Establish_route, A.Renew_route, A.Subscribe_event],
      StorageInstance,
    ),
    providerScope(storageFetch, [A.Discover]),
    providerScope(
      storageFetch,
      [A.Call, A.Establish_route, A.Renew_route, A.Subscribe_event],
      StorageInstance,
    ),
    providerScope(metricsSource, [A.Discover]),
    providerScope(
      metricsSource, [A.Call, A.Establish_route, A.Renew_route], StorageInstance
    ),
  ]
  if not noLez:
    cliScopes.add(providerScope(lezPrimary, [A.Discover]))
    cliScopes.add(
      providerScope(
        lezPrimary, [A.Call, A.Establish_route, A.Renew_route], lezInst
      )
    )
  var rules = @[
    allowRule(nodelib.CliInstance, cliScopes),
    allowRule(
      StorageInstance,
      [
        providerScope(storagePrimary, [A.Publish_event]),
        providerScope(storageFetch, [A.Publish_event]),
      ],
    ),
  ]
  sortSet(rules)
  dc.policy.arm_Capability_authority.rules = rules

  dc.orchestration = Opt.some(
    LcnDcOrchestration(
      start: Opt.some(starts),
      restart: Opt.some(
        LcnDcRestart(
          kind: LcnDcRestartKind.Backoff,
          arm_Backoff: LcnDcRestartARBackoffMap(
            initial_delay_ms: 500,
            max_delay_ms: 2000,
            multiplier: 2,
            stable_ms: 2000,
          ),
        )
      ),
      preparations: Opt.some(@[storageStopPreparation()]),
      prepare_grace_ms: Opt.some(uint32(PrepareGraceMs)),
    )
  )

  let bytes = encode(dc).valueOr:
    die("node daemon-config failed to encode")
  writeBytesFile(outFile, bytes)
  echo outFile

proc cmdRuntimeId(opts: seq[(string, string)]) =
  let sessDir = reqOpt(opts, "session-dir")
  let s = Session(dir: sessDir)
  let (dc, _) = readDaemonConfig(s).valueOr:
    die("cannot read daemon-config in " & sessDir & ": " & error)
  echo dc.runtime.runtime_instance_id

proc main() =
  let (pos, opts, flags) = parseFlags(commandLineParams())
  if pos.len == 0 or "--help" in flags or "-h" in flags:
    echo "Usage:"
    echo "  lcn-pack pack-all (--key FILE --kid KID --out DIR | --stage-only DIR) [--version 0.5.0] [--modules all|csv] [--platform OS/ARCH[/ABI]]"
    echo "  lcn-pack <stage-module|seeder-config|node-config|runtime-id> [OPTIONS]"
    quit(if pos.len == 0: 1 else: 0)
  case pos[0]
  of "pack-all":
    cmdPackAll(opts)
  of "stage-module":
    cmdStageModule(opts)
  of "seeder-config":
    cmdSeederConfig(opts)
  of "node-config":
    cmdNodeConfig(opts, flags)
  of "runtime-id":
    cmdRuntimeId(opts)
  else:
    die("unknown subcommand: " & pos[0])

when isMainModule:
  main()
