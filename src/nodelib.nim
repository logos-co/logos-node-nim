## Self-contained 5-module Logos Core node configuration, policy, ordering,
## W3-S preparation, and fingerprint builder for `lcn-node` and `lcn-keygen`.
##
## Modules hosted under one `logosd` (all `hosted_dynamic`, `placement: "process"`):
##   1. `storage`    (`storage_module`)    + implements `lcn.storage_fetch`
##   2. `lez_rln`    (`lez_rln_module`)    offline operator binding (127.0.0.1:9)
##   3. `rln`        (`rln_module`)        offline devnet registry, route -> `lez_rln`
##   4. `delivery`   (`delivery_module`)   loopback Waku/Messaging, route -> `rln`
##   5. `blockchain` (`blockchain_module`) standalone devnet on loopback (v2 + extends v1)
##
## Every library BLAKE3-256 digest, contract root, and configuration declaration is
## computed from the packaged Nix artifacts at runtime; nothing is hard-coded.

import std/[nativesockets, net, os, posix, strutils]
import results
import bearssl/hash
import logos_sdk_common/cbor
import logos_sdk_common/commitment
import logos_sdk_common/contracts/rc_types
import logos_sdk_common/crypto/blake3
import logos_sdk_common/iface/accept
import logos_daemon/[daemon_config_types, sessioninit]
from logos_core/authority/scopes import encode, sortSet
from logos_core/permissions import HostAmbient, HostAmbientConstraints

const
  StorageModule* = "storage_module"
  StorageInstance* = "storage"
  LezRlnModule* = "lez_rln_module"
  LezRlnInstance* = "lez_rln"
  RlnModule* = "rln_module"
  RlnInstance* = "rln"
  DeliveryModule* = "delivery_module"
  DeliveryInstance* = "delivery"
  BlockchainModule* = "blockchain_module"
  BlockchainInstance* = "blockchain"
  CliInstance* = "lcn_call"

  LoopbackHost* = "127.0.0.1"
  OfflineNtp* = "127.0.0.1:9"
  OfflineSequencerUrl* = "http://127.0.0.1:9/"
  DevnetRlnRegistryId* =
    "logos:devnet:0000000000000000000000000000000000000000000000000000000000000001"
  DevnetRlnIdentifier* = "logos-devnet-rln"

  StopDeadlineMs* = 15_000
  PrepareDeadlineMs* = 15_000
  PrepareGraceMs* = 20_000
  ShutdownGraceMs* = 20_000
  WriteStallMs* = 10_000

var dieName* = "lcn-node"

proc die*(msg: string) {.noreturn.} =
  try:
    stderr.writeLine(dieName & ": " & msg)
  except IOError:
    discard
  quit(1)

proc hexOf*(b: openArray[byte]): string =
  for x in b:
    result.add(toHex(x, 2).toLowerAscii)

proc blake3Hex*(b: openArray[byte]): string =
  hexOf(blake3(b))

proc fileHash*(path: string): seq[byte] =
  if not fileExists(path):
    die(path & " does not exist")
  let bytes = readFile(path)
  @(blake3(bytes.toOpenArrayByte(0, bytes.high)))

proc sha256File*(path: string): seq[byte] =
  if not fileExists(path):
    die(path & " does not exist")
  let bytes = readFile(path)
  var ctx: Sha256Context
  ctx.sha256Init()
  if bytes.len > 0:
    ctx.sha256Update(unsafeAddr bytes[0], csize_t(bytes.len))
  result = newSeq[byte](32)
  ctx.sha256Out(addr result[0])

proc readBytes*(path: string): seq[byte] =
  if not fileExists(path):
    die(path & " does not exist")
  let s = readFile(path)
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc writeMode*(path, contents: string, mode: int) =
  writeFile(path, contents)
  discard posix.chmod(cstring(path), Mode(mode))

proc freePort*(): uint16 =
  ## A loopback port free on both UDP and TCP (127.0.0.1).
  for _ in 0 ..< 50:
    let u = newSocket(Domain.AF_INET, SockType.SOCK_DGRAM, Protocol.IPPROTO_UDP)
    u.bindAddr(Port(0), LoopbackHost)
    let port = u.getLocalAddr()[1]
    let t = newSocket(Domain.AF_INET, SockType.SOCK_STREAM, Protocol.IPPROTO_TCP)
    var ok = true
    try:
      t.bindAddr(port, LoopbackHost)
    except OSError:
      ok = false
    t.close()
    u.close()
    if ok:
      return uint16(port)
  die("no free loopback port available on " & LoopbackHost)

proc rootOf*(path: string, interfaces: openArray[string] = []): seq[byte] =
  if not fileExists(path):
    die(path & " does not exist")
  let set = acceptContractSet(readFile(path), interfaces).valueOr:
    die(path & ": " & error)
  @(set.primary.root)

proc commitment*(root: seq[byte]): SchemaCommitment =
  SchemaCommitment(schema_root: root)

proc mapField(v: CborValue, key: string): CborValue =
  if v.isNil or v.kind != ckMap:
    return nil
  for e in v.entries:
    if e.key.kind == ckText and e.key.text == key:
      return e.value
  nil

proc blockchainRoots*(shareDir: string): (seq[byte], seq[byte]) =
  ## Returns `(v2PrimaryRoot, v1ExtendedRoot)` for `blockchain_module`, verifying
  ## that `blockchain_module.cddl` agrees with `blockchain_module.lcnbd`.
  let cddlPath = shareDir / "blockchain_module.cddl"
  let descPath = shareDir / "blockchain_module.lcnbd"
  let v2FromCddl = rootOf(cddlPath)
  let raw = readBytes(descPath)
  let desc = decodeCbor(raw).valueOr:
    die(descPath & ": invalid CBOR: " & $error)
  let docs = mapField(desc, "documents")
  if docs.isNil or docs.kind != ckArray:
    die(descPath & ": missing documents array")
  var
    v2FromDesc: seq[byte]
    v1FromDesc: seq[byte]
  for doc in docs.items:
    let place = mapField(doc, "place")
    let root = mapField(doc, "root")
    if place.isNil or place.kind != ckText or root.isNil or root.kind != ckBytes or
        root.bytes.len != 32:
      continue
    if place.text == "primary" and v2FromDesc.len == 0:
      v2FromDesc = root.bytes
    elif place.text == "extends" and v1FromDesc.len == 0:
      v1FromDesc = root.bytes
  if v2FromDesc.len != 32:
    die(descPath & ": missing primary document root")
  if v2FromDesc != v2FromCddl:
    die(descPath & ": primary root does not match " & cddlPath)
  if v1FromDesc.len != 32:
    die(descPath & ": missing extended v1 contract root")
  (v2FromCddl, v1FromDesc)

proc blockchainSchemaCommitment*(
    configCddlPath: string
): LogosNSModuleConfigurationSchemaCommitment =
  if not fileExists(configCddlPath):
    die(configCddlPath & " does not exist")
  let doc = readFile(configCddlPath)
  let accepted = acceptContractSet(doc).valueOr:
    die(configCddlPath & ": " & error)
  let model = accepted.primary.model
  let rootDecl = model.find("blockchain_config.root").valueOr:
    die(configCddlPath & ": missing blockchain_config.root")
  LogosNSModuleConfigurationSchemaCommitment(
    schema_root: @(schemaRoot(model)),
    schema_subtree_root: @(declarationRoot(model, rootDecl)),
  )

proc blockchainDeclaration*(configCddlPath: string): seq[byte] =
  encode(
    LogosNSModuleConfigurationConfigurationDeclaration(
      schema: LogosNSModuleConfigurationSchemaBinding(
        document: readFile(configCddlPath),
        root: "blockchain_config.root",
        schema_commitment: blockchainSchemaCommitment(configCddlPath),
      )
    )
  ).valueOr:
    die("blockchain configuration declaration does not encode")

proc blockchainConfigCbor*(
    deploymentPath: string, port, blendPort: uint16, logLevel = "info"
): seq[byte] =
  ## Offline loopback single-node devnet config for `blockchain_module`,
  ## pinned to `deploymentPath` by its SHA-256 digest (G441).
  if port == 0 or blendPort == 0 or port == blendPort:
    die("blockchain swarm and blend ports must be non-zero and distinct")
  let sha = sha256File(deploymentPath)
  let extAddr = "/ip4/" & LoopbackHost & "/udp/" & $port & "/quic-v1"
  doAssert LoopbackHost == "127.0.0.1"
  doAssert extAddr.startsWith("/ip4/127.0.0.1/")
  doAssert OfflineNtp == "127.0.0.1:9"
  let v = cborMap(
    (
      cbor"deployment",
      cborMap((cbor"file", cbor(deploymentPath)), (cbor"sha256", cbor(sha))),
    ),
    (
      cbor"network",
      cborMap(
        (cbor"listen_host", cbor(LoopbackHost)),
        (cbor"port", cbor(uint64(port))),
        (cbor"nat", cbor"static"),
        (cbor"external_address", cbor(extAddr)),
      ),
    ),
    (cbor"blend", cborMap((cbor"port", cbor(uint64(blendPort))))),
    (
      cbor"time",
      cborMap(
        (cbor"ntp_server", cbor(OfflineNtp)),
        (cbor"update_interval", cbor(3600'u64)),
      ),
    ),
    (cbor"cryptarchia", cborMap((cbor"prolonged_bootstrap_period", cbor(5'u64)))),
    (cbor"log", cborMap((cbor"level", cbor(logLevel)))),
  )
  encodeCbor(v)

proc storageConfigCbor*(
    bootstrap: openArray[string] = [], importRoots: openArray[string] = []
): seq[byte] =
  var netEntries = @[
    (cbor"listen_ip", cbor(LoopbackHost)),
    (cbor"nat", cborMap((cbor"extip", cbor(LoopbackHost)))),
  ]
  if bootstrap.len > 0:
    var bs: seq[CborValue]
    for spr in bootstrap:
      bs.add(cbor(spr))
    netEntries.add((cbor"bootstrap", CborValue(kind: ckArray, items: bs)))
  var topEntries = @[
    (cbor"network", cborMap(netEntries)),
    (cbor"log", cborMap((cbor"level", cbor"info"))),
  ]
  if importRoots.len > 0:
    var roots: seq[CborValue]
    for r in importRoots:
      roots.add(cbor(r))
    topEntries.add(
      (cbor"files", cborMap((cbor"import_roots", CborValue(kind: ckArray, items: roots))))
    )
  encodeCbor(cborMap(topEntries))

proc lezRlnConfigCbor*(logLevel = "info"): seq[byte] =
  ## Offline operator binding: `network` is omitted so `Binding::Operator`
  ## answers `accepted: true` locally and never contacts testnet.lez.logos.co.
  encodeCbor(
    cborMap(
      (cbor"sequencer_url", cbor(OfflineSequencerUrl)),
      (cbor"log", cborMap((cbor"level", cbor(logLevel)))),
    )
  )

proc rlnConfigCbor*(): seq[byte] =
  encodeCbor(
    cborMap(
      (cbor"epoch_size_sec", cbor(10'u64)),
      (cbor"max_epoch_gap", cbor(1'u64)),
      (
        cbor"registries",
        cborArray(cborMap((cbor"registry_id", cbor(DevnetRlnRegistryId)))),
      ),
      (cbor"rate_limit", cbor(20'u64)),
      (cbor"provision", cbor(false)),
      (cbor"log", cborMap((cbor"level", cbor"info"))),
    )
  )

proc deliveryConfigCbor*(): seq[byte] =
  encodeCbor(
    cborMap(
      (cbor"listen_ip", cbor(LoopbackHost)),
      (cbor"tcp_port", cbor(0'u64)),
      (cbor"quic", cbor(true)),
      (cbor"discv5", cbor(false)),
      (cbor"discovery", cbor"none"),
      (cbor"mix", cbor(false)),
      (cbor"dns_name_servers", cborArray(cbor(LoopbackHost))),
      (
        cbor"rln",
        cborMap(
          (cbor"registry_id", cbor(DevnetRlnRegistryId)),
          (cbor"rln_identifier", cbor(DevnetRlnIdentifier)),
          (cbor"epoch_size_sec", cbor(10'u64)),
          (cbor"max_epoch_gap", cbor(1'u64)),
        ),
      ),
      (cbor"log_level", cbor"info"),
    )
  )

proc deliveryStandaloneConfigCbor*(): seq[byte] =
  ## Loopback-only offline delivery config without RLN route requirement
  ## (for dynamically instantiated packaged delivery_module instances).
  encodeCbor(
    cborMap(
      (cbor"listen_ip", cbor(LoopbackHost)),
      (cbor"tcp_port", cbor(0'u64)),
      (cbor"quic", cbor(true)),
      (cbor"discv5", cbor(false)),
      (cbor"discovery", cbor"none"),
      (cbor"mix", cbor(false)),
      (cbor"dns_name_servers", cborArray(cbor(LoopbackHost))),
      (cbor"log_level", cbor"info"),
    )
  )

proc artifact*(id, path: string): LcnAppArtifact =
  if not fileExists(path):
    die(path & " does not exist")
  LcnAppArtifact(id: id, local_path: path, hash: fileHash(path))

proc hosted*(a: LcnAppArtifact): LcnAppImplementation =
  LcnAppImplementation(
    kind: LcnAppImplementationKind.Process_hosted_dynamic,
    arm_Process_hosted_dynamic: LcnAppImplementationARProcessHostedDynamicMap(artifact: a),
  )

proc providerScope*(
    root: seq[byte], kinds: openArray[LcnApActionKind], providerInstance = ""
): LcnApScope =
  var actions: seq[LcnApAction]
  for k in kinds:
    actions.add LcnApAction(kind: k)
  sortSet(actions)
  let providers =
    if providerInstance.len > 0:
      Opt.some(LcnApSelector(instances: Opt.some(@[providerInstance])))
    else:
      Opt.none(LcnApSelector)
  LcnApScope(
    kind: LcnApScopeKind.lcn_Ap_provider_access,
    arm_lcn_Ap_provider_access: LcnApProviderAccess(
      contract: LcnApProviderAccessContractChoice(
        kind: LcnApProviderAccessContractChoiceKind.logos_Schema_commitment,
        arm_logos_Schema_commitment: commitment(root),
      ),
      actions: actions,
      providers: providers,
    ),
  )

proc rcScope*(methods: openArray[string]): LcnApScope =
  var decls: seq[LcnApDecl]
  for m in methods:
    decls.add LcnApDecl(kind: LcnApDeclKind.Tstr, arm_Tstr: m)
  sortSet(decls)
  LcnApScope(
    kind: LcnApScopeKind.lcn_Ap_runtime_control,
    arm_lcn_Ap_runtime_control: LcnApRuntimeControl(methods: Opt.some(decls)),
  )

proc allowRule*(instance: string, scopes: openArray[LcnApScope]): LcnApRule =
  var list = @scopes
  sortSet(list)
  LcnApRule(
    kind: LcnApRuleKind.lcn_Ap_allow,
    arm_lcn_Ap_allow: LcnApAllow(
      subject: LcnApSubject(instances: Opt.some(@[instance])), scopes: list
    ),
  )

proc factEntry(m: LcnAppModule): seq[byte] =
  ## The entry the instance's retained facts come from, without `local_path`
  ## and `provisioned_configuration` (`store.nim` `factBytes`).
  var e = m
  if e.implementation.kind == LcnAppImplementationKind.Process_hosted_dynamic:
    e.implementation.arm_Process_hosted_dynamic.artifact.local_path = "-"
  e.provisioned_configuration = Opt.none(seq[byte])
  encode(e).valueOr:
    die("module entry does not encode")

type
  NodePaths* = object
    moduleHost*: string
    storagePackage*: string
    lezRlnPackage*: string
    rlnPackage*: string
    deliveryPackage*: string
    blockchainPackage*: string
    blockchainDeployment*: string
    storageFetchCddl*: string

  NodeConfig* = object
    bytes*: seq[byte]
    # Contract roots
    storagePrimary*, storageFetch*: seq[byte]
    lezRlnPrimary*, rlnPrimary*, deliveryPrimary*: seq[byte]
    blockchainV2*, blockchainV1*: seq[byte]
    # Library hashes (BLAKE3-256)
    storageHash*, lezRlnHash*, rlnHash*, deliveryHash*, blockchainHash*: seq[byte]
    # Configuration declarations
    storageDecl*, lezRlnDecl*, rlnDecl*, deliveryDecl*, blockchainDecl*: seq[byte]
    # Retained-fact module entries
    storageEntry*, lezRlnEntry*, rlnEntry*, deliveryEntry*, blockchainEntry*: seq[byte]
    permissions*: seq[byte]
    # First-run port choices
    port*, blendPort*: uint16
    # Resolved paths
    moduleHost*: string
    storageLib*, lezRlnLib*, rlnLib*, deliveryLib*, blockchainLib*: string
    deployment*: string

proc libPath*(pkgDir, baseName: string): string =
  pkgDir / "lib" / (DynlibFormat % baseName)

proc nodeConfig*(
    paths: NodePaths,
    port = freePort(),
    blendPort = freePort(),
    runtimeId = "assigned-by-init",
): NodeConfig =
  if not fileExists(paths.moduleHost):
    die(paths.moduleHost & " does not exist")
  if not fileExists(paths.storageFetchCddl):
    die(paths.storageFetchCddl & " does not exist")

  # Storage
  let fetchDoc = readFile(paths.storageFetchCddl)
  let
    storagePrimary = rootOf(paths.storagePackage / "storage_module.cddl", [fetchDoc])
    storageFetch = rootOf(paths.storageFetchCddl)
    storageDecl = readBytes(paths.storagePackage / "configuration-declaration.cbor")
    storageLib = libPath(paths.storagePackage, "logos_storage_module")
    storageArt = artifact(StorageModule, storageLib)

  # LEZ RLN
  let
    lezRlnPrimary = rootOf(paths.lezRlnPackage / "lez_rln_module.cddl")
    lezRlnDecl = readBytes(paths.lezRlnPackage / "configuration-declaration.cbor")
    lezRlnLib = libPath(paths.lezRlnPackage, "logos_lez_rln_module")
    lezRlnArt = artifact(LezRlnModule, lezRlnLib)

  # RLN
  let
    rlnPrimary = rootOf(paths.rlnPackage / "rln_module.cddl")
    rlnDecl = readBytes(paths.rlnPackage / "configuration-declaration.cbor")
    rlnLib = libPath(paths.rlnPackage, "logos_rln_module")
    rlnArt = artifact(RlnModule, rlnLib)

  # Delivery
  let
    deliveryPrimary = rootOf(paths.deliveryPackage / "delivery_module.cddl")
    deliveryDecl = readBytes(paths.deliveryPackage / "configuration-declaration.cbor")
    deliveryLib = libPath(paths.deliveryPackage, "logos_delivery_module")
    deliveryArt = artifact(DeliveryModule, deliveryLib)

  # Blockchain
  let
    bcShare = paths.blockchainPackage / "share" / "logos-blockchain-module"
    (bcV2, bcV1) = blockchainRoots(bcShare)
    bcDecl = blockchainDeclaration(bcShare / "blockchain_config.cddl")
    bcValue = blockchainConfigCbor(paths.blockchainDeployment, port, blendPort)
    bcLib = libPath(paths.blockchainPackage, "logos_blockchain_module")
    bcArt = artifact(BlockchainModule, bcLib)

  var dc = defaultDaemonConfig(runtimeId)
  dc.runtime.stop_deadline_ms = Opt.some(uint32(StopDeadlineMs))
  dc.runtime.shutdown_grace_ms = Opt.some(uint32(ShutdownGraceMs))
  dc.runtime.module_host = Opt.some(paths.moduleHost)
  dc.transport =
    Opt.some(LcnAppTransport(write_stall_timeout_ms: Opt.some(uint32(WriteStallMs))))

  let modules = @[
    LcnAppModule(
      instance: StorageInstance,
      module: StorageModule,
      implementation: hosted(storageArt),
      primary_contract: Opt.some(commitment(storagePrimary)),
      implements: Opt.some(@[commitment(storageFetch)]),
      configuration: Opt.some(storageDecl),
      provisioned_configuration: Opt.some(storageConfigCbor()),
      state_assignment: Opt.some(StorageInstance),
    ),
    LcnAppModule(
      instance: LezRlnInstance,
      module: LezRlnModule,
      implementation: hosted(lezRlnArt),
      primary_contract: Opt.some(commitment(lezRlnPrimary)),
      configuration: Opt.some(lezRlnDecl),
      provisioned_configuration: Opt.some(lezRlnConfigCbor()),
      state_assignment: Opt.some(LezRlnInstance),
    ),
    LcnAppModule(
      instance: RlnInstance,
      module: RlnModule,
      implementation: hosted(rlnArt),
      primary_contract: Opt.some(commitment(rlnPrimary)),
      configuration: Opt.some(rlnDecl),
      provisioned_configuration: Opt.some(rlnConfigCbor()),
      state_assignment: Opt.some(RlnInstance),
    ),
    LcnAppModule(
      instance: DeliveryInstance,
      module: DeliveryModule,
      implementation: hosted(deliveryArt),
      primary_contract: Opt.some(commitment(deliveryPrimary)),
      configuration: Opt.some(deliveryDecl),
      provisioned_configuration: Opt.some(deliveryConfigCbor()),
      state_assignment: Opt.some(DeliveryInstance),
    ),
    LcnAppModule(
      instance: BlockchainInstance,
      module: BlockchainModule,
      implementation: hosted(bcArt),
      primary_contract: Opt.some(commitment(bcV2)),
      extends: Opt.some(@[commitment(bcV1)]),
      configuration: Opt.some(bcDecl),
      provisioned_configuration: Opt.some(bcValue),
      state_assignment: Opt.some(BlockchainInstance),
    ),
  ]
  dc.modules = Opt.some(modules)

  # Ordering: lez_rln before rln, rln before delivery.
  dc.ordering = Opt.some(
    @[
      LcnAppOrdering(prerequisite: LezRlnInstance, dependent: RlnInstance),
      LcnAppOrdering(prerequisite: RlnInstance, dependent: DeliveryInstance),
    ]
  )

  # [G110] Initial permissions: profile minimum (host-ambient) for all 5 modules.
  let ambient =
    @[LcnAppPermissionSetting(permission: HostAmbient, constraints: HostAmbientConstraints)]
  var initial = @[
    LcnAppInitialSettings(module: StorageModule, permissions: ambient),
    LcnAppInitialSettings(module: LezRlnModule, permissions: ambient),
    LcnAppInitialSettings(module: RlnModule, permissions: ambient),
    LcnAppInitialSettings(module: DeliveryModule, permissions: ambient),
    LcnAppInitialSettings(module: BlockchainModule, permissions: ambient),
  ]
  sortSet(initial)
  dc.permissions = Opt.some(LcnDcPermissions(initial: Opt.some(initial)))

  # Policy (capability-authority, recovery: true).
  type A = LcnApActionKind
  let rcRouteMethods = ["close_route", "establish_route", "renew_route"]
  var rules = @[
    # rln -> runtime-control + lez_rln
    allowRule(
      RlnInstance,
      [
        rcScope(rcRouteMethods),
        providerScope(lezRlnPrimary, [A.Discover]),
        providerScope(
          lezRlnPrimary, [A.Call, A.Establish_route, A.Renew_route], LezRlnInstance
        ),
      ],
    ),
    # delivery -> runtime-control + rln (rln_module defines events, so unconstrained
    # RouteAccess requires subscribe-event alongside call/establish-route/renew-route)
    allowRule(
      DeliveryInstance,
      [
        rcScope(rcRouteMethods),
        providerScope(rlnPrimary, [A.Discover]),
        providerScope(
          rlnPrimary,
          [A.Call, A.Establish_route, A.Renew_route, A.Subscribe_event],
          RlnInstance,
        ),
      ],
    ),
    # lcn_call -> all 5 modules (+ discover on lcn.storage_fetch and blockchain v1)
    allowRule(
      CliInstance,
      [
        providerScope(storagePrimary, [A.Discover]),
        providerScope(
          storagePrimary,
          [A.Call, A.Establish_route, A.Renew_route, A.Subscribe_event],
          StorageInstance,
        ),
        providerScope(storageFetch, [A.Discover]),
        providerScope(lezRlnPrimary, [A.Discover]),
        providerScope(
          lezRlnPrimary, [A.Call, A.Establish_route, A.Renew_route], LezRlnInstance
        ),
        providerScope(rlnPrimary, [A.Discover]),
        providerScope(
          rlnPrimary,
          [A.Call, A.Establish_route, A.Renew_route, A.Subscribe_event],
          RlnInstance,
        ),
        providerScope(deliveryPrimary, [A.Discover]),
        providerScope(
          deliveryPrimary,
          [A.Call, A.Establish_route, A.Renew_route, A.Subscribe_event],
          DeliveryInstance,
        ),
        providerScope(bcV2, [A.Discover]),
        providerScope(
          bcV2,
          [A.Call, A.Establish_route, A.Renew_route, A.Subscribe_event],
          BlockchainInstance,
        ),
        providerScope(bcV1, [A.Discover]),
        providerScope(
          bcV1,
          [A.Call, A.Establish_route, A.Renew_route, A.Subscribe_event],
          BlockchainInstance,
        ),
      ],
    ),
    # publish-event for modules that emit events
    allowRule(StorageInstance, [providerScope(storagePrimary, [A.Publish_event])]),
    allowRule(RlnInstance, [providerScope(rlnPrimary, [A.Publish_event])]),
    allowRule(DeliveryInstance, [providerScope(deliveryPrimary, [A.Publish_event])]),
    allowRule(BlockchainInstance, [providerScope(bcV2, [A.Publish_event])]),
  ]
  sortSet(rules)
  dc.policy.arm_Capability_authority.rules = rules

  # W3-S orchestration: start all 5 modules + preparations for storage and delivery.
  dc.orchestration = Opt.some(
    LcnDcOrchestration(
      start: Opt.some(
        @[
          StorageInstance,
          LezRlnInstance,
          RlnInstance,
          DeliveryInstance,
          BlockchainInstance,
        ]
      ),
      preparations: Opt.some(
        @[
          LcnDcPreparation(
            instance: Opt.some(StorageInstance),
            `method`: "stop",
            deadline_ms: uint32(PrepareDeadlineMs),
            undo: Opt.some(
              LcnDcPreparationUndo(
                `method`: "start", deadline_ms: uint32(PrepareDeadlineMs)
              )
            ),
          ),
          LcnDcPreparation(
            instance: Opt.some(DeliveryInstance),
            `method`: "stop",
            deadline_ms: uint32(PrepareDeadlineMs),
            undo: Opt.some(
              LcnDcPreparationUndo(
                `method`: "start", deadline_ms: uint32(PrepareDeadlineMs)
              )
            ),
          ),
        ]
      ),
      prepare_grace_ms: Opt.some(uint32(PrepareGraceMs)),
    )
  )

  let bytes = encode(dc).valueOr:
    die("the daemon configuration does not encode")
  let permissions = encode(dc.permissions.get).valueOr:
    die("the permissions section does not encode")

  NodeConfig(
    bytes: bytes,
    storagePrimary: storagePrimary,
    storageFetch: storageFetch,
    lezRlnPrimary: lezRlnPrimary,
    rlnPrimary: rlnPrimary,
    deliveryPrimary: deliveryPrimary,
    blockchainV2: bcV2,
    blockchainV1: bcV1,
    storageHash: storageArt.hash,
    lezRlnHash: lezRlnArt.hash,
    rlnHash: rlnArt.hash,
    deliveryHash: deliveryArt.hash,
    blockchainHash: bcArt.hash,
    storageDecl: storageDecl,
    lezRlnDecl: lezRlnDecl,
    rlnDecl: rlnDecl,
    deliveryDecl: deliveryDecl,
    blockchainDecl: bcDecl,
    storageEntry: factEntry(modules[0]),
    lezRlnEntry: factEntry(modules[1]),
    rlnEntry: factEntry(modules[2]),
    deliveryEntry: factEntry(modules[3]),
    blockchainEntry: factEntry(modules[4]),
    permissions: permissions,
    port: port,
    blendPort: blendPort,
    moduleHost: paths.moduleHost,
    storageLib: storageLib,
    lezRlnLib: lezRlnLib,
    rlnLib: rlnLib,
    deliveryLib: deliveryLib,
    blockchainLib: bcLib,
    deployment: paths.blockchainDeployment,
  )
