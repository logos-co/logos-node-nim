## lcn-pack: package-staging and daemon-config generator for Wave 5 Step N-6b
## (packaged Logos Core node over a loopback Storage seeder + logos_package_manager).
##
## Subcommands:
##   lcn-pack stage-module --module <lez_rln|rln|delivery> --package NAME --version VER
##                         --out-dir DIR [--log-level LEVEL]
##   lcn-pack seeder-config --import-root DIR --out FILE
##   lcn-pack node-config --bootstrap-spr SPR --catalog-locator HEX --catalog-digest HEX
##                        --out FILE [--runtime-id ID] [--allow-runtime-pins]
##                        [--lez-instance NAME] [--lez-version VER] [--lez-state STATE]
##                        [--transfer-from OLD_INST] [--no-lez]
##   lcn-pack runtime-id --session-dir DIR

import std/[os, strutils]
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
      if eq > 0:
        opts.add((a[2 ..< eq], a[eq + 1 .. ^1]))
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

proc cmdStageModule(opts: seq[(string, string)]) =
  let
    which = reqOpt(opts, "module")
    pkgName = reqOpt(opts, "package")
    pkgVer = reqOpt(opts, "version")
    outDir = reqOpt(opts, "out-dir")
    logLevel = getOpt(opts, "log-level", "info")

  var
    modName, libBase, pkgDir, cddlFile: string
    defaultCfg: seq[byte]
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
  else:
    die("unsupported --module '" & which & "' (expected lez_rln, rln, or delivery)")

  let
    primaryRoot = rootOf(cddlFile)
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

  let modEntry = cborMap(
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
  )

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
    storagePkg, storageFetchCddl: string,
    bootstrap: openArray[string] = [],
    importRoots: openArray[string] = [],
): (LcnAppModule, seq[byte], seq[byte]) =
  let
    fetchDoc = readFile(storageFetchCddl)
    storagePrimary = rootOf(storagePkg / "storage_module.cddl", [fetchDoc])
    storageFetch = rootOf(storageFetchCddl)
    storageDecl = readBytes(storagePkg / "configuration-declaration.cbor")
    storageLib = libPath(storagePkg, "logos_storage_module")
    storageArt = artifact(StorageModule, storageLib)
    rec = LcnAppModule(
      instance: StorageInstance,
      module: StorageModule,
      implementation: hosted(storageArt),
      primary_contract: Opt.some(commitment(storagePrimary)),
      implements: Opt.some(@[commitment(storageFetch)]),
      configuration: Opt.some(storageDecl),
      provisioned_configuration: Opt.some(storageConfigCbor(bootstrap, importRoots)),
      state_assignment: Opt.some(StorageInstance),
    )
  (rec, storagePrimary, storageFetch)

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

  let (storageRec, storagePrimary, storageFetch) =
    storageModuleRecord(storagePkg, fetchCddl, importRoots = [importRoot])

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
      ],
    ),
    allowRule(StorageInstance, [providerScope(storagePrimary, [A.Publish_event])]),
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
    lezVer = getOpt(opts, "lez-version", "1.0.0")
    lezState = getOpt(opts, "lez-state", lezInst)
    transferFrom = getOpt(opts, "transfer-from", "")
    moduleHost = envPath("LCN_NODE_MODULE_HOST")
    storagePkg = envPath("LCN_NODE_STORAGE_MODULE")
    lezPkg = envPath("LCN_NODE_LEZ_RLN_MODULE")
    fetchCddl = envPath("LCN_NODE_STORAGE_FETCH_CDDL")

  if catDigest.len != 32:
    die("--catalog-digest must be 32 bytes (64 hex digits)")

  let (storageRec, storagePrimary, storageFetch) =
    storageModuleRecord(storagePkg, fetchCddl, bootstrap = [bootstrapSpr])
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
  # - lcn_call -> storage (+ lez_rln when configured)
  # - NO rules for package_manager (logosd S9-S14 cover it)
  # - NO rules for rln_module or delivery_module (Option 2 auto-grants cover runtime --package)
  # - NO manual rule for orchestrator (logosd v0.3.0 preparationGrants covers implements/extends)
  type A = LcnApActionKind
  var cliScopes = @[
    providerScope(storagePrimary, [A.Discover]),
    providerScope(
      storagePrimary,
      [A.Call, A.Establish_route, A.Renew_route, A.Subscribe_event],
      StorageInstance,
    ),
    providerScope(storageFetch, [A.Discover]),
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
    allowRule(StorageInstance, [providerScope(storagePrimary, [A.Publish_event])]),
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
    echo "Usage: lcn-pack <stage-module|seeder-config|node-config|runtime-id> [OPTIONS]"
    quit(if pos.len == 0: 1 else: 0)
  case pos[0]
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
