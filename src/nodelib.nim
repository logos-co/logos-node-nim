## Self-contained 7-module Logos Core node configuration, policy, ordering,
## W3-S preparation, state-transfer, and fingerprint builder for `lcn-node`,
## `lcn-keygen`, and `lcn-pack`.
##
## Modules hosted under one `logosd` (all `hosted_dynamic`, `placement: "process"`):
##   1. `storage`          (`storage_module`)                       + implements `lcn.storage_fetch`, `lcn.metrics_source`
##   2. `lez_rln`          (`lez_rln_module`)                       offline devnet or Testnet v0.4 LEZ sequencer
##   3. `rln`              (`rln_module`)                           route -> `lez_rln`
##   4. `membership_alloc` (`membership_allocation_client_module`)  sponsored RLN membership allocation client
##   5. `delivery`         (`delivery_module`)                      route -> `rln`, implements `lcn.metrics_source`
##   6. `blockchain`       (`blockchain_module`)                    v4 + extends v3, v2 and v1 + implements `lcn.metrics_source`, `blockchain_public_read`, `blockchain_public_send`
##   7. `openmetrics`      (`openmetrics_module`)                   127.0.0.1 HTTP /health & /metrics, least-privilege `lcn.metrics_source` -> {blockchain, storage, delivery}
##
## Every library BLAKE3-256 digest, contract root, and configuration declaration is
## computed from the packaged Nix artifacts at runtime; nothing is hard-coded.

import std/[algorithm, json, nativesockets, net, os, posix, sequtils, strutils]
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
  MembershipAllocModule* = "membership_allocation_client_module"
  MembershipAllocInstance* = "membership_alloc"
  DeliveryModule* = "delivery_module"
  DeliveryInstance* = "delivery"
  BlockchainModule* = "blockchain_module"
  BlockchainInstance* = "blockchain"
  OpenmetricsModule* = "openmetrics_module"
  OpenmetricsInstance* = "openmetrics"
  ChatModule* = "chat_module"
  MembershipAllocationModule* = "membership_allocation_module"
  LezCoreModule* = "lez_core"
  LezIndexerModule* = "lez_indexer_module"
  CliInstance* = "lcn_call"

  PolicyClassesFormat = "logos-core-nim.policy-classes.v2"
  ## [G476] The classes of `blockchain_module` the operator's CLI instance holds. The
  ## module's other two, `public-read` and `public-send`, are held by nobody (G1453).
  OperatorClasses* =
    ["chain-read", "keys", "node-status", "pow-mining", "spend", "wallet-read"]

  LoopbackHost* = "127.0.0.1"
  WildcardHost* = "0.0.0.0"
  OfflineNtp* = "127.0.0.1:9"
  TestnetNtp* = "pool.ntp.org:123"
  OfflineSequencerUrl* = "http://127.0.0.1:9/"
  TestnetSequencerUrl* = "https://testnet.lez.logos.co/"

  DevnetRlnRegistryId* =
    "logos:devnet:0000000000000000000000000000000000000000000000000000000000000001"
  ## "logos-devnet-rln" in 32 bytes, hex: the RLN module takes no other form.
  DevnetRlnIdentifier* =
    "6c6f676f732d6465766e65742d726c6e00000000000000000000000000000000"

  ## Live `logos.test` (`logos-delivery-module` v0.4.2 `rln_presets.cpp`) LEZ v0.4.1 registries:
  ##   relay: base58 GZFUHLEcsGeQFXHeKJGGGWXU1meq385vXGYqnQttW26P
  ##   mix:   base58 3eZZ7jwyqZkv3y2x6sYXfbTkn2jkYMMNzEbgTmAWsNi8
  TestnetRlnRelayRegistryId* =
    "logos:testnet:e72240617cdefc92c4f7ec302bbc0127e74ea426ec5680fcea4ba3058071c834"
  TestnetRlnMixRegistryId* =
    "logos:testnet:2756ac22cb2497e09aed09b7a9ff73d433b70218c9d0226291a1650ac23ea185"
  ## sha256("rln/logos-delivery/v0.0.1")
  TestnetRlnRelayId* =
    "5e269b6a19fce081f5808b13442dcbc3522197638dd38df5a28bc4e55236b977"
  ## ASCII "mix-rln-spam-protection/v1" zero-padded to 32 bytes
  TestnetRlnMixId* =
    "6d69782d726c6e2d7370616d2d70726f74656374696f6e2f7631000000000000"
  TestnetRlnMixMetadataTopic* = "/mix/1/metadata/proto"
  TestnetRlnRelayEpochSec* = 600'u64
  TestnetRlnRelayRateLimit* = 600'u64
  TestnetRlnMixEpochSec* = 10'u64
  TestnetRlnMixMaxEpochGap* = 3'u64

  TestnetBlockchainPort* = 3000'u16
  TestnetBlendPort* = 3400'u16
  TestnetDeliveryDiscv5Port* = 9000'u16
  TestnetDeliveryTcpPort* = 30303'u16
  TestnetStoragePort* = 8070'u16
  TestnetMetricsPort* = 9464'u16

  StopDeadlineMs* = 15_000
  PrepareDeadlineMs* = 15_000
  OpenmetricsPrepareDeadlineMs* = 5_000
  PrepareGraceMs* = 20_000
  ShutdownGraceMs* = 20_000
  WriteStallMs* = 10_000

type
  NetworkProfile* = enum
    npDevnet
    npTestnet04

  InstanceNames* = object
    storage*: string
    lezRln*: string
    rln*: string
    membershipAlloc*: string
    delivery*: string
    blockchain*: string
    openmetrics*: string

proc defaultInstanceNames*(): InstanceNames =
  InstanceNames(
    storage: StorageInstance,
    lezRln: LezRlnInstance,
    rln: RlnInstance,
    membershipAlloc: MembershipAllocInstance,
    delivery: DeliveryInstance,
    blockchain: BlockchainInstance,
    openmetrics: OpenmetricsInstance,
  )

proc networkName*(n: NetworkProfile): string =
  case n
  of npDevnet: "devnet"
  of npTestnet04: "testnet-0.4"

var dieName* = "lcn-node"

proc die*(msg: string) {.noreturn.} =
  try:
    stderr.writeLine(dieName & ": " & msg)
  except IOError:
    discard
  quit(1)

proc parseNetwork*(s: string): NetworkProfile =
  case s
  of "devnet": npDevnet
  of "testnet-0.4": npTestnet04
  else: die("unknown --network '" & s & "' (expected devnet or testnet-0.4)")

proc nextGeneration*(base, current: string): string =
  ## Advances an instance name to its next generation (`foo` -> `foo_g2` -> `foo_g3`).
  let prefix = base & "_g"
  if current.startsWith(prefix):
    try:
      let g = parseInt(current[prefix.len .. ^1])
      if g >= 2:
        return prefix & $(g + 1)
    except ValueError:
      discard
  prefix & "2"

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

proc implemented*(contract: string, documents: openArray[string]): seq[string] =
  ## Those of the interface `documents`, as paths, that the text of `contract` names
  ## under `_implements`. A reader refuses one too many, and names one that is missing.
  let named = implementsOf(contract)
  if named.len == 0:
    return
  for path in documents:
    if not fileExists(path):
      continue
    let its = acceptContractSet(readFile(path)).valueOr:
      continue
    if its.primary.root in named:
      result.add path

type
  ContractFile* = object ## A contract that `policy-classes.json` names.
    name*: string ## `v4`, or the interface's name
    path*: string
    public*: bool ## an interface, for callers whom the operator does not know (G1453)

  ClassedContract* = object
    ## One contract of `policy-classes.json`, with the declaration roots of the
    ## operator classes' methods and events under it. v4 and the interfaces have none.
    version*: string
    public*: bool
    root*: seq[byte]
    methods*, events*: seq[LcnApDecl]

proc blockchainContracts*(shareDir: string): Result[seq[ContractFile], string] =
  ## The contracts of `policy-classes.json` with their files: the versions, the newest
  ## first, and then the interfaces, which a file of format 1 does not have.
  let path = shareDir / "policy-classes.json"
  var found: seq[(int, ContractFile)]
  try:
    let doc = parseFile(path)
    let public = doc{"interfaces"}.getElems.mapIt(it.getStr)
    for name, file in doc["contracts"]:
      let its =
        ContractFile(name: name, path: shareDir / file.getStr, public: name in public)
      let version = if its.public: 0 else: parseInt(name[1 .. ^1])
      found.add((version, its))
  except CatchableError as e:
    return err(path & ": " & e.msg)
  found.sort(
    proc(a, b: (int, ContractFile)): int =
      cmp(b[0], a[0])
  )
  ok(found.mapIt(it[1]))

proc classedRoot(contracts: openArray[ClassedContract], version: string): seq[byte] =
  for c in contracts:
    if c.version == version:
      return c.root

proc sortedRoots(roots: openArray[seq[byte]]): seq[seq[byte]] =
  roots.sorted(
    proc(a, b: seq[byte]): int =
      cmpBytes(a, b)
  )

proc mapField(v: CborValue, key: string): CborValue =
  if v.isNil or v.kind != ckMap:
    return nil
  for e in v.entries:
    if e.key.kind == ckText and e.key.text == key:
      return e.value
  nil

proc blockchainRoots*(
    shareDir: string, interfaces: openArray[string]
): (seq[byte], seq[seq[byte]], seq[seq[byte]]) =
  ## Returns `(primaryRoot, extendedRoots, implementedRoots)` for `blockchain_module`,
  ## the last two sorted by bytes, verifying that `blockchain_module.cddl` agrees with
  ## `blockchain_module.lcnbd`. `interfaces`: the paths of their documents.
  let cddlPath = shareDir / "blockchain_module.cddl"
  let descPath = shareDir / "blockchain_module.lcnbd"
  let fromCddl =
    rootOf(cddlPath, implemented(readFile(cddlPath), interfaces).mapIt(readFile(it)))
  let raw = readBytes(descPath)
  let desc = decodeCbor(raw).valueOr:
    die(descPath & ": invalid CBOR: " & $error)
  let docs = mapField(desc, "documents")
  if docs.isNil or docs.kind != ckArray:
    die(descPath & ": missing documents array")
  var
    primary: seq[byte]
    extended, implements: seq[seq[byte]]
  for doc in docs.items:
    let place = mapField(doc, "place")
    let root = mapField(doc, "root")
    if place.isNil or place.kind != ckText or root.isNil or root.kind != ckBytes or
        root.bytes.len != 32:
      continue
    if place.text == "primary" and primary.len == 0:
      primary = root.bytes
    elif place.text == "extends":
      extended.add root.bytes
    elif place.text == "interface":
      implements.add root.bytes
  if primary.len != 32:
    die(descPath & ": missing primary document root")
  if primary != fromCddl:
    die(descPath & ": primary root does not match " & cddlPath)
  if extended.len == 0:
    die(descPath & ": missing extended contract roots")
  (primary, sortedRoots(extended), sortedRoots(implements))

proc closedObject(
    where: string,
    n: JsonNode,
    required: openArray[string],
    optional: openArray[string] = [],
) =
  if n.isNil or n.kind != JObject:
    die(where & ": not an object")
  for k in required:
    if not n.hasKey(k):
      die(where & ": missing \"" & k & "\"")
  for k, _ in n.pairs:
    if k notin required and k notin optional:
      die(where & ": unknown member \"" & k & "\"")

proc blockchainClasses*(classesPath, metricsSourceCddl: string): seq[ClassedContract] =
  ## [G476, G1453] Reads `blockchain_module`'s `policy-classes.json` (format 2): each
  ## contract, its root, and the declaration roots of the methods and events of
  ## `OperatorClasses` under it, each name resolved in that contract's own schema. A
  ## class outside `OperatorClasses` is granted to nobody, and an operator class the
  ## file does not have is an error [IMPL].
  if not fileExists(classesPath):
    die(classesPath & " does not exist")
  let doc =
    try:
      parseJson(readFile(classesPath))
    except CatchableError as e:
      die(classesPath & ": " & e.msg)
  # First: another format may have other members.
  if doc{"format"}.getStr != PolicyClassesFormat:
    die(classesPath & ": the format is not " & PolicyClassesFormat)
  closedObject(
    classesPath, doc, ["format", "module", "contracts", "interfaces", "classes"]
  )
  if doc["module"].getStr != BlockchainModule:
    die(classesPath & ": the module is not " & BlockchainModule)
  if doc["contracts"].kind != JObject or doc["interfaces"].kind != JArray or
      doc["classes"].kind != JArray:
    die(classesPath & ": \"contracts\", \"interfaces\" or \"classes\" has the wrong type")
  let public = doc["interfaces"].getElems.mapIt(it.getStr)
  for name in public:
    if not doc["contracts"].hasKey(name):
      die(classesPath & ": an interface is not among the contracts")
  for e in doc["classes"].items:
    closedObject(classesPath, e, ["class", "contract", "methods", "events"], ["remote"])
    if not doc["contracts"].hasKey(e["contract"].getStr):
      die(classesPath & ": a class names a contract the file does not have")
    let remote = e{"remote"}.getStr
    if e.hasKey("remote") and remote notin ["never", "public"]:
      die(classesPath & ": \"remote\" is neither \"never\" nor \"public\"")
    if (remote == "public") != (e["contract"].getStr in public):
      die(classesPath & ": \"public\" stands on the classes of an interface, and only there")
    if e["methods"].kind != JArray or e["events"].kind != JArray:
      die(classesPath & ": a class's \"methods\" or \"events\" is not an array")
  let contracts = blockchainContracts(parentDir(classesPath)).valueOr:
    die(error)
  # With one there the CLI would have a way past a person's deny on v3 (G1453).
  for e in doc["classes"].items:
    if e["contract"].getStr == contracts[0].name:
      die(
        classesPath & ": the class " & e["class"].getStr & " stands on " &
          contracts[0].name & ", the main contract, which has none"
      )
  let documents = metricsSourceCddl & contracts.filterIt(it.public).mapIt(it.path)
  var found: seq[string]
  for its in contracts:
    if not fileExists(its.path):
      die(its.path & " does not exist")
    let text = readFile(its.path)
    let accepted = acceptContractSet(
      text, implemented(text, documents).mapIt(readFile(it))
    ).valueOr:
      die(its.path & ": " & error)
    let model = accepted.primary.model
    if (model.role == srInterface) != its.public:
      die(classesPath & ": \"interfaces\" does not say what " & its.path & " is")
    var c = ClassedContract(
      version: its.name, public: its.public, root: @(accepted.primary.root)
    )
    for e in doc["classes"].items:
      let class = e["class"].getStr
      if e["contract"].getStr != its.name or class notin OperatorClasses:
        continue
      found.add class
      for (member, into) in [("methods", addr c.methods), ("events", addr c.events)]:
        for n in e[member].items:
          let decl = model.find(n.getStr).valueOr:
            die(classesPath & ": " & its.path & " does not declare " & n.getStr)
          into[].add LcnApDecl(
            kind: LcnApDeclKind.Bstr, arm_Bstr: @(declarationRoot(model, decl))
          )
    sortSet(c.methods)
    sortSet(c.events)
    result.add c
  for class in OperatorClasses:
    if class notin found:
      die(classesPath & ": no class \"" & class & "\"")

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
    deploymentPath: string,
    port, blendPort: uint16,
    logLevel = "info",
    network = npDevnet,
): seq[byte] =
  ## Config for `blockchain_module`.
  ## - `npDevnet`: offline loopback single-node devnet pinned to `deploymentPath` by SHA-256 (G441).
  ## - `npTestnet04`: Testnet v0.4 public QUIC (3000) + Blend (3400), `"built-in"` or `--genesis` file.
  if port == 0 or blendPort == 0 or port == blendPort:
    die("blockchain swarm and blend ports must be non-zero and distinct")

  let deploymentVal =
    if deploymentPath.len > 0:
      cborMap(
        (cbor"file", cbor(deploymentPath)),
        (cbor"sha256", cbor(sha256File(deploymentPath))),
      )
    else:
      cbor"built-in"

  case network
  of npDevnet:
    let extAddr = "/ip4/" & LoopbackHost & "/udp/" & $port & "/quic-v1"
    doAssert LoopbackHost == "127.0.0.1"
    doAssert extAddr.startsWith("/ip4/127.0.0.1/")
    doAssert OfflineNtp == "127.0.0.1:9"
    let v = cborMap(
      (cbor"deployment", deploymentVal),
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
      (cbor"metrics", cborMap((cbor"open_metrics", cbor(true)))),
      (cbor"log", cborMap((cbor"level", cbor(logLevel)))),
    )
    encodeCbor(v)
  of npTestnet04:
    let v = cborMap(
      (cbor"deployment", deploymentVal),
      (
        cbor"network",
        cborMap(
          (cbor"listen_host", cbor(WildcardHost)),
          (cbor"port", cbor(uint64(port))),
          (cbor"nat", cbor"traversal"),
        ),
      ),
      (cbor"blend", cborMap((cbor"port", cbor(uint64(blendPort))))),
      (cbor"time", cborMap((cbor"ntp_server", cbor(TestnetNtp)))),
      (cbor"metrics", cborMap((cbor"open_metrics", cbor(true)))),
      (cbor"log", cborMap((cbor"level", cbor(logLevel)))),
    )
    encodeCbor(v)

proc storageConfigCbor*(
    bootstrap: openArray[string] = [],
    importRoots: openArray[string] = [],
    network = npDevnet,
): seq[byte] =
  var netEntries: seq[(CborValue, CborValue)]
  case network
  of npDevnet:
    netEntries = @[
      (cbor"listen_ip", cbor(LoopbackHost)),
      (cbor"nat", cborMap((cbor"extip", cbor(LoopbackHost)))),
    ]
  of npTestnet04:
    netEntries = @[
      (cbor"listen_ip", cbor(WildcardHost)),
      (cbor"listen_port", cbor(uint64(TestnetStoragePort))),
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

proc lezRlnConfigCbor*(logLevel = "info", network = npDevnet): seq[byte] =
  ## - `npDevnet`: offline operator binding (`network` omitted so `Binding::Operator`
  ##   answers `accepted: true` locally and never contacts testnet.lez.logos.co).
  ## - `npTestnet04`: LEZ testnet sequencer with `"network": "testnet"`.
  case network
  of npDevnet:
    encodeCbor(
      cborMap(
        (cbor"sequencer_url", cbor(OfflineSequencerUrl)),
        (cbor"log", cborMap((cbor"level", cbor(logLevel)))),
      )
    )
  of npTestnet04:
    encodeCbor(
      cborMap(
        (cbor"sequencer_url", cbor(TestnetSequencerUrl)),
        (cbor"network", cbor"testnet"),
        (cbor"log", cborMap((cbor"level", cbor(logLevel)))),
      )
    )

proc rlnConfigCbor*(network = npDevnet): seq[byte] =
  case network
  of npDevnet:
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
  of npTestnet04:
    encodeCbor(
      cborMap(
        (cbor"epoch_size_sec", cbor(TestnetRlnRelayEpochSec)),
        (cbor"max_epoch_gap", cbor(1'u64)),
        (
          cbor"registries",
          cborArray(
            cborMap(
              (cbor"registry_id", cbor(TestnetRlnRelayRegistryId)),
              (cbor"epoch_size_sec", cbor(TestnetRlnRelayEpochSec)),
              (cbor"max_epoch_gap", cbor(1'u64)),
            ),
            cborMap(
              (cbor"registry_id", cbor(TestnetRlnMixRegistryId)),
              (cbor"epoch_size_sec", cbor(TestnetRlnMixEpochSec)),
              (cbor"max_epoch_gap", cbor(TestnetRlnMixMaxEpochGap)),
            ),
          ),
        ),
        (cbor"rate_limit", cbor(TestnetRlnRelayRateLimit)),
        (cbor"provision", cbor(false)),
        (cbor"log", cborMap((cbor"level", cbor"info"))),
      )
    )

proc membershipAllocConfigCbor*(logLevel = "info"): seq[byte] =
  encodeCbor(cborMap((cbor"log_level", cbor(logLevel))))

proc chatConfigCbor*(logLevel = "info"): seq[byte] =
  let lvl =
    case logLevel.strip.toLowerAscii
    of "error", "warn", "info", "debug", "trace":
      logLevel.strip.toLowerAscii
    else:
      "info"
  encodeCbor(cborMap((cbor"log_level", cbor(lvl))))

proc membershipAllocationConfigCbor*(logLevel = "info"): seq[byte] =
  ## `membership_allocation_module_configuration.cddl` restricts `log_level` to
  ## `"error" / "warn" / "info" / "debug"` (clamp `"trace"` -> `"debug"`).
  let lvl =
    case logLevel.strip.toLowerAscii
    of "error", "warn", "info", "debug":
      logLevel.strip.toLowerAscii
    of "trace":
      "debug"
    else:
      "info"
  encodeCbor(cborMap((cbor"log_level", cbor(lvl))))

proc deliveryConfigCbor*(network = npDevnet): seq[byte] =
  case network
  of npDevnet:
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
  of npTestnet04:
    encodeCbor(
      cborMap(
        (cbor"preset", cbor"logos.test"),
        (cbor"listen_ip", cbor(WildcardHost)),
        (cbor"tcp_port", cbor(uint64(TestnetDeliveryTcpPort))),
        (cbor"discv5_udp_port", cbor(uint64(TestnetDeliveryDiscv5Port))),
        (cbor"discv5", cbor(true)),
        (cbor"quic", cbor(true)),
        (cbor"dns_name_servers", cborArray(cbor"1.1.1.1", cbor"8.8.8.8")),
        (
          cbor"rln",
          cborMap(
            (cbor"registry_id", cbor(TestnetRlnRelayRegistryId)),
            (cbor"rln_identifier", cbor(TestnetRlnRelayId)),
            (cbor"epoch_size_sec", cbor(TestnetRlnRelayEpochSec)),
            (cbor"max_epoch_gap", cbor(1'u64)),
          ),
        ),
        (
          cbor"mix_rln",
          cborMap(
            (cbor"registry_id", cbor(TestnetRlnMixRegistryId)),
            (cbor"metadata_topic", cbor(TestnetRlnMixMetadataTopic)),
            (cbor"rln_identifier", cbor(TestnetRlnMixId)),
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

proc openmetricsConfigCbor*(
    port: uint16,
    withTargets = true,
): seq[byte] =
  ## Always binds strictly to `127.0.0.1` so `/metrics` and `/health` are never
  ## exposed on public interfaces. Targets omit `provider` so `openmetrics_module`
  ## discovers providers by module name over `AllRuntimeVisible`, strictly scoped
  ## by the Capability Authority policy to `{blockchain, storage, delivery}`.
  doAssert LoopbackHost == "127.0.0.1"
  var targetItems: seq[CborValue] = @[]
  if withTargets:
    targetItems = @[
      cborMap(
        (cbor"name", cbor(BlockchainModule)),
        (cbor"label", cbor"blockchain"),
        (cbor"format", cbor"text"),
      ),
      cborMap(
        (cbor"name", cbor(StorageModule)),
        (cbor"label", cbor"storage"),
        (cbor"format", cbor"data"),
      ),
      cborMap(
        (cbor"name", cbor(DeliveryModule)),
        (cbor"label", cbor"delivery"),
        (cbor"format", cbor"text"),
      ),
    ]
  encodeCbor(
    cborMap(
      (cbor"listen_host", cbor(LoopbackHost)),
      (cbor"port", cbor(uint64(port))),
      (cbor"auto_start", cbor(true)),
      (cbor"scrape_timeout_ms", cbor(5000'u64)),
      (cbor"targets", CborValue(kind: ckArray, items: targetItems)),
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

proc providerScopeInstances*(
    root: seq[byte],
    kinds: openArray[LcnApActionKind],
    providerInstances: openArray[string],
    access = Opt.none(LcnApAccess),
): LcnApScope =
  var actions: seq[LcnApAction]
  for k in kinds:
    actions.add LcnApAction(kind: k)
  sortSet(actions)
  let providers =
    if providerInstances.len > 0:
      var insts = @providerInstances
      sortSet(insts)
      Opt.some(LcnApSelector(instances: Opt.some(insts)))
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
      access: access,
    ),
  )

proc providerScope*(
    root: seq[byte], kinds: openArray[LcnApActionKind], providerInstance = ""
): LcnApScope =
  if providerInstance.len > 0:
    providerScopeInstances(root, kinds, [providerInstance])
  else:
    providerScopeInstances(root, kinds, [])

proc classScopes*(c: ClassedContract, instance: string): seq[LcnApScope] =
  ## [G476] What a subject that holds the classes in `c` is granted on `instance`:
  ## `discover` with no access, one call scope with the classes' methods, and one
  ## subscription scope with their events. One access list per scope: a route that
  ## leaves a list out asks for all of it, which a scope limiting it does not cover.
  type A = LcnApActionKind
  result.add providerScope(c.root, [A.Discover])
  if c.methods.len > 0:
    result.add providerScopeInstances(
      c.root,
      [A.Call, A.Establish_route, A.Renew_route],
      [instance],
      Opt.some(LcnApAccess(methods: Opt.some(c.methods))),
    )
  if c.events.len > 0:
    result.add providerScopeInstances(
      c.root,
      [A.Establish_route, A.Renew_route, A.Subscribe_event],
      [instance],
      Opt.some(LcnApAccess(subscribe_events: Opt.some(c.events))),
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

proc factEntry*(m: LcnAppModule): seq[byte] =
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
    membershipAllocPackage*: string
    deliveryPackage*: string
    blockchainPackage*: string
    openmetricsPackage*: string
    blockchainDeployment*: string
    storageFetchCddl*: string
    metricsSourceCddl*: string

  NodeConfig* = object
    bytes*: seq[byte]
    # Contract roots
    storagePrimary*, storageFetch*, metricsSource*: seq[byte]
    lezRlnPrimary*, rlnPrimary*, membershipAllocPrimary*: seq[byte]
    deliveryPrimary*, openmetricsPrimary*: seq[byte]
    blockchainV4*, blockchainV3*, blockchainV2*, blockchainV1*: seq[byte]
    blockchainPublic*: seq[(string, seq[byte])] ## the module's interfaces, by name
    # Library hashes (BLAKE3-256)
    storageHash*, lezRlnHash*, rlnHash*, membershipAllocHash*: seq[byte]
    deliveryHash*, blockchainHash*, openmetricsHash*: seq[byte]
    # Configuration declarations
    storageDecl*, lezRlnDecl*, rlnDecl*, membershipAllocDecl*: seq[byte]
    deliveryDecl*, blockchainDecl*, openmetricsDecl*: seq[byte]
    # Retained-fact module entries
    storageEntry*, lezRlnEntry*, rlnEntry*, membershipAllocEntry*: seq[byte]
    deliveryEntry*, blockchainEntry*, openmetricsEntry*: seq[byte]
    permissions*: seq[byte]
    # First-run port & profile choices
    network*: NetworkProfile
    port*, blendPort*, metricsPort*: uint16
    instances*: InstanceNames
    # Resolved paths
    moduleHost*: string
    storageLib*, lezRlnLib*, rlnLib*, membershipAllocLib*: string
    deliveryLib*, blockchainLib*, openmetricsLib*: string
    deployment*: string

proc libPath*(pkgDir, baseName: string): string =
  pkgDir / "lib" / (DynlibFormat % baseName)

proc nodeConfig*(
    paths: NodePaths,
    port = freePort(),
    blendPort = freePort(),
    metricsPort = freePort(),
    runtimeId = "assigned-by-init",
    network = npDevnet,
    instances = defaultInstanceNames(),
    stateTransfers: openArray[LcnAppStateTransfer] = [],
    genesisPath = "",
): NodeConfig =
  if not fileExists(paths.moduleHost):
    die(paths.moduleHost & " does not exist")
  if not fileExists(paths.storageFetchCddl):
    die(paths.storageFetchCddl & " does not exist")
  if not fileExists(paths.metricsSourceCddl):
    die(paths.metricsSourceCddl & " does not exist")

  let
    fetchDoc = readFile(paths.storageFetchCddl)
    metricsDoc = readFile(paths.metricsSourceCddl)
    storageFetch = rootOf(paths.storageFetchCddl)
    metricsSource = rootOf(paths.metricsSourceCddl)

  # Storage (implements lcn.storage_fetch + lcn.metrics_source)
  let
    storagePrimary = rootOf(paths.storagePackage / "storage_module.cddl", [fetchDoc, metricsDoc])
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

  # Membership Allocation Client
  let
    macPrimary = rootOf(
      paths.membershipAllocPackage / "membership_allocation_client_module.cddl"
    )
    macDecl = readBytes(paths.membershipAllocPackage / "configuration-declaration.cbor")
    macLib = libPath(
      paths.membershipAllocPackage, "logos_membership_allocation_client_module"
    )
    macArt = artifact(MembershipAllocModule, macLib)

  # Delivery (implements lcn.metrics_source)
  let
    deliveryPrimary =
      rootOf(paths.deliveryPackage / "delivery_module.cddl", [metricsDoc])
    deliveryDecl = readBytes(paths.deliveryPackage / "configuration-declaration.cbor")
    deliveryLib = libPath(paths.deliveryPackage, "logos_delivery_module")
    deliveryArt = artifact(DeliveryModule, deliveryLib)

  # Blockchain (v4 + extends v3, v2 and v1 + implements lcn.metrics_source and its two
  # public interfaces)
  let
    bcShare = paths.blockchainPackage / "share" / "logos-blockchain-module"
    # The rules are read from the package the node runs, like the record.
    bcClassesPath = bcShare / "policy-classes.json"
    bcClasses = blockchainClasses(bcClassesPath, paths.metricsSourceCddl)
    bcContracts = blockchainContracts(bcShare).valueOr:
      die(error)
    (bcPrimary, bcExtended, bcImplements) = blockchainRoots(
      bcShare, paths.metricsSourceCddl & bcContracts.filterIt(it.public).mapIt(it.path)
    )
    bcPublic = bcClasses.filterIt(it.public).mapIt((it.version, it.root))
    bcV4 = classedRoot(bcClasses, "v4")
    bcV3 = classedRoot(bcClasses, "v3")
    bcV2 = classedRoot(bcClasses, "v2")
    bcV1 = classedRoot(bcClasses, "v1")
    bcDecl = blockchainDeclaration(bcShare / "blockchain_config.cddl")
    effectiveDeployment =
      if genesisPath.len > 0:
        genesisPath
      elif network == npDevnet:
        paths.blockchainDeployment
      else:
        ""
    bcValue =
      blockchainConfigCbor(effectiveDeployment, port, blendPort, network = network)
    bcLib = libPath(paths.blockchainPackage, "logos_blockchain_module")
    bcArt = artifact(BlockchainModule, bcLib)

  if bcClasses.len - bcPublic.len != 4 or bcPrimary != bcV4 or
      bcExtended != sortedRoots([bcV3, bcV2, bcV1]) or
      bcImplements != sortedRoots(metricsSource & bcPublic.mapIt(it[1])):
    die(
      bcClassesPath & ": its contracts are not those of blockchain_module.lcnbd" &
        " (v4, extending v3, v2 and v1, with lcn.metrics_source and its interfaces)"
    )

  # OpenMetrics (consumes lcn.metrics_source, serves 127.0.0.1 HTTP /health & /metrics)
  let
    omPrimary = rootOf(paths.openmetricsPackage / "openmetrics_module.cddl")
    omDecl = readBytes(paths.openmetricsPackage / "configuration-declaration.cbor")
    omLib = libPath(paths.openmetricsPackage, "logos_openmetrics_module")
    omArt = artifact(OpenmetricsModule, omLib)

  var dc = defaultDaemonConfig(runtimeId)
  dc.runtime.stop_deadline_ms = Opt.some(uint32(StopDeadlineMs))
  dc.runtime.shutdown_grace_ms = Opt.some(uint32(ShutdownGraceMs))
  dc.runtime.module_host = Opt.some(paths.moduleHost)
  dc.transport =
    Opt.some(LcnAppTransport(write_stall_timeout_ms: Opt.some(uint32(WriteStallMs))))

  var storageImplements = @[commitment(storageFetch), commitment(metricsSource)]
  if cmpBytes(storageImplements[0].schema_root, storageImplements[1].schema_root) > 0:
    swap(storageImplements[0], storageImplements[1])

  let modules = @[
    LcnAppModule(
      instance: instances.storage,
      module: StorageModule,
      implementation: hosted(storageArt),
      primary_contract: Opt.some(commitment(storagePrimary)),
      implements: Opt.some(storageImplements),
      configuration: Opt.some(storageDecl),
      provisioned_configuration: Opt.some(storageConfigCbor(network = network)),
      state_assignment: Opt.some(instances.storage),
    ),
    LcnAppModule(
      instance: instances.lezRln,
      module: LezRlnModule,
      implementation: hosted(lezRlnArt),
      primary_contract: Opt.some(commitment(lezRlnPrimary)),
      configuration: Opt.some(lezRlnDecl),
      provisioned_configuration: Opt.some(lezRlnConfigCbor(network = network)),
      state_assignment: Opt.some(instances.lezRln),
    ),
    LcnAppModule(
      instance: instances.rln,
      module: RlnModule,
      implementation: hosted(rlnArt),
      primary_contract: Opt.some(commitment(rlnPrimary)),
      configuration: Opt.some(rlnDecl),
      provisioned_configuration: Opt.some(rlnConfigCbor(network = network)),
      state_assignment: Opt.some(instances.rln),
    ),
    LcnAppModule(
      instance: instances.membershipAlloc,
      module: MembershipAllocModule,
      implementation: hosted(macArt),
      primary_contract: Opt.some(commitment(macPrimary)),
      configuration: Opt.some(macDecl),
      provisioned_configuration: Opt.some(membershipAllocConfigCbor()),
      state_assignment: Opt.some(instances.membershipAlloc),
    ),
    LcnAppModule(
      instance: instances.delivery,
      module: DeliveryModule,
      implementation: hosted(deliveryArt),
      primary_contract: Opt.some(commitment(deliveryPrimary)),
      implements: Opt.some(@[commitment(metricsSource)]),
      configuration: Opt.some(deliveryDecl),
      provisioned_configuration: Opt.some(deliveryConfigCbor(network = network)),
      state_assignment: Opt.some(instances.delivery),
    ),
    LcnAppModule(
      instance: instances.blockchain,
      module: BlockchainModule,
      implementation: hosted(bcArt),
      primary_contract: Opt.some(commitment(bcPrimary)),
      extends: Opt.some(bcExtended.mapIt(commitment(it))),
      implements: Opt.some(bcImplements.mapIt(commitment(it))),
      configuration: Opt.some(bcDecl),
      provisioned_configuration: Opt.some(bcValue),
      state_assignment: Opt.some(instances.blockchain),
    ),
    LcnAppModule(
      instance: instances.openmetrics,
      module: OpenmetricsModule,
      implementation: hosted(omArt),
      primary_contract: Opt.some(commitment(omPrimary)),
      configuration: Opt.some(omDecl),
      provisioned_configuration: Opt.some(openmetricsConfigCbor(metricsPort)),
      state_assignment: Opt.some(instances.openmetrics),
    ),
  ]
  dc.modules = Opt.some(modules)

  if stateTransfers.len > 0:
    dc.state_transfers = Opt.some(@stateTransfers)

  # Ordering: true startup prerequisites (`lez_rln -> rln -> delivery`).
  # `openmetrics` scrapes lazily on demand and is listed last in `orchestration.start`
  # so stopping `storage`/`delivery`/`blockchain` for maintenance does not block it.
  dc.ordering = Opt.some(
    @[
      LcnAppOrdering(prerequisite: instances.lezRln, dependent: instances.rln),
      LcnAppOrdering(prerequisite: instances.rln, dependent: instances.delivery),
    ]
  )

  # [G110] Initial permissions: profile minimum (host-ambient) for all 7 modules.
  let ambient =
    @[LcnAppPermissionSetting(permission: HostAmbient, constraints: HostAmbientConstraints)]
  var initial = @[
    LcnAppInitialSettings(module: StorageModule, permissions: ambient),
    LcnAppInitialSettings(module: LezRlnModule, permissions: ambient),
    LcnAppInitialSettings(module: RlnModule, permissions: ambient),
    LcnAppInitialSettings(module: MembershipAllocModule, permissions: ambient),
    LcnAppInitialSettings(module: DeliveryModule, permissions: ambient),
    LcnAppInitialSettings(module: BlockchainModule, permissions: ambient),
    LcnAppInitialSettings(module: OpenmetricsModule, permissions: ambient),
  ]
  sortSet(initial)
  dc.permissions = Opt.some(LcnDcPermissions(initial: Opt.some(initial)))

  # Policy (capability-authority, recovery: true).
  type A = LcnApActionKind
  let rcRouteMethods = ["close_route", "establish_route", "renew_route"]
  var operatorBlockchain: seq[LcnApScope]
  for c in bcClasses:
    operatorBlockchain.add classScopes(c, instances.blockchain)
  var rules = @[
    # rln -> runtime-control + lez_rln
    allowRule(
      instances.rln,
      [
        rcScope(rcRouteMethods),
        providerScope(lezRlnPrimary, [A.Discover]),
        providerScope(
          lezRlnPrimary, [A.Call, A.Establish_route, A.Renew_route], instances.lezRln
        ),
      ],
    ),
    # delivery -> runtime-control + rln (rln_module defines events, so unconstrained
    # RouteAccess requires subscribe-event alongside call/establish-route/renew-route)
    allowRule(
      instances.delivery,
      [
        rcScope(rcRouteMethods),
        providerScope(rlnPrimary, [A.Discover]),
        providerScope(
          rlnPrimary,
          [A.Call, A.Establish_route, A.Renew_route, A.Subscribe_event],
          instances.rln,
        ),
      ],
    ),
    # openmetrics -> runtime-control + least-privilege lcn.metrics_source ONLY to {blockchain, storage, delivery}
    allowRule(
      instances.openmetrics,
      [
        rcScope(rcRouteMethods),
        providerScope(metricsSource, [A.Discover]),
        providerScopeInstances(
          metricsSource,
          [A.Call, A.Establish_route, A.Renew_route],
          [instances.blockchain, instances.storage, instances.delivery],
        ),
      ],
    ),
    # lcn_call, the operator's local CLI instance -> all 7 modules. A scope covers one
    # contract, so storage's and delivery's interfaces have scopes of their own; on
    # blockchain's lcn.metrics_source it has discover alone, since no class of the
    # module's names collect_metrics. On blockchain it holds the classes of
    # `OperatorClasses` under v3, v2 and v1. No other subject holds one: `spend`, `keys`
    # and `pow-mining` go to no remote caller (`remote: never`, G476). On v4 and on the
    # module's two public interfaces it has discover alone, which a call needs on every
    # contract of the provider. A class on v4 too would pass a person's deny on v3 by.
    allowRule(
      CliInstance,
      @[
        providerScope(storagePrimary, [A.Discover]),
        providerScope(
          storagePrimary,
          [A.Call, A.Establish_route, A.Renew_route, A.Subscribe_event],
          instances.storage,
        ),
        providerScope(storageFetch, [A.Discover]),
        providerScope(
          storageFetch,
          [A.Call, A.Establish_route, A.Renew_route, A.Subscribe_event],
          instances.storage,
        ),
        providerScope(metricsSource, [A.Discover]),
        providerScopeInstances(
          metricsSource,
          [A.Call, A.Establish_route, A.Renew_route],
          [instances.storage, instances.delivery],
        ),
        providerScope(lezRlnPrimary, [A.Discover]),
        providerScope(
          lezRlnPrimary, [A.Call, A.Establish_route, A.Renew_route], instances.lezRln
        ),
        providerScope(rlnPrimary, [A.Discover]),
        providerScope(
          rlnPrimary,
          [A.Call, A.Establish_route, A.Renew_route, A.Subscribe_event],
          instances.rln,
        ),
        providerScope(macPrimary, [A.Discover]),
        providerScope(
          macPrimary,
          [A.Call, A.Establish_route, A.Renew_route],
          instances.membershipAlloc,
        ),
        providerScope(deliveryPrimary, [A.Discover]),
        providerScope(
          deliveryPrimary,
          [A.Call, A.Establish_route, A.Renew_route, A.Subscribe_event],
          instances.delivery,
        ),
        providerScope(omPrimary, [A.Discover]),
        providerScope(
          omPrimary, [A.Call, A.Establish_route, A.Renew_route], instances.openmetrics
        ),
      ] & operatorBlockchain,
    ),
    # publish-event for modules that emit events, storage's on lcn.storage_fetch too
    allowRule(
      instances.storage,
      [
        providerScope(storagePrimary, [A.Publish_event]),
        providerScope(storageFetch, [A.Publish_event]),
      ],
    ),
    allowRule(instances.rln, [providerScope(rlnPrimary, [A.Publish_event])]),
    allowRule(instances.delivery, [providerScope(deliveryPrimary, [A.Publish_event])]),
    # Asked of the contract of the subscriber's route (G1453): v3 for the operator's
    # CLI, v4 for whom a person's own allow without a version is.
    allowRule(
      instances.blockchain,
      [providerScope(bcV4, [A.Publish_event]), providerScope(bcV3, [A.Publish_event])],
    ),
  ]
  sortSet(rules)
  dc.policy.arm_Capability_authority.rules = rules

  # W3-S orchestration: start all 7 modules + preparations for storage, delivery, and openmetrics.
  dc.orchestration = Opt.some(
    LcnDcOrchestration(
      start: Opt.some(
        @[
          instances.storage,
          instances.lezRln,
          instances.rln,
          instances.membershipAlloc,
          instances.delivery,
          instances.blockchain,
          instances.openmetrics,
        ]
      ),
      preparations: Opt.some(
        @[
          LcnDcPreparation(
            instance: Opt.some(instances.storage),
            `method`: "stop",
            deadline_ms: uint32(PrepareDeadlineMs),
            undo: Opt.some(
              LcnDcPreparationUndo(
                `method`: "start", deadline_ms: uint32(PrepareDeadlineMs)
              )
            ),
          ),
          LcnDcPreparation(
            instance: Opt.some(instances.delivery),
            `method`: "stop",
            deadline_ms: uint32(PrepareDeadlineMs),
            undo: Opt.some(
              LcnDcPreparationUndo(
                `method`: "start", deadline_ms: uint32(PrepareDeadlineMs)
              )
            ),
          ),
          LcnDcPreparation(
            instance: Opt.some(instances.openmetrics),
            `method`: "stop",
            deadline_ms: uint32(OpenmetricsPrepareDeadlineMs),
            undo: Opt.some(
              LcnDcPreparationUndo(
                `method`: "start", deadline_ms: uint32(OpenmetricsPrepareDeadlineMs)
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
    metricsSource: metricsSource,
    lezRlnPrimary: lezRlnPrimary,
    rlnPrimary: rlnPrimary,
    membershipAllocPrimary: macPrimary,
    deliveryPrimary: deliveryPrimary,
    blockchainV4: bcV4,
    blockchainPublic: bcPublic,
    blockchainV3: bcV3,
    blockchainV2: bcV2,
    blockchainV1: bcV1,
    openmetricsPrimary: omPrimary,
    storageHash: storageArt.hash,
    lezRlnHash: lezRlnArt.hash,
    rlnHash: rlnArt.hash,
    membershipAllocHash: macArt.hash,
    deliveryHash: deliveryArt.hash,
    blockchainHash: bcArt.hash,
    openmetricsHash: omArt.hash,
    storageDecl: storageDecl,
    lezRlnDecl: lezRlnDecl,
    rlnDecl: rlnDecl,
    membershipAllocDecl: macDecl,
    deliveryDecl: deliveryDecl,
    blockchainDecl: bcDecl,
    openmetricsDecl: omDecl,
    storageEntry: factEntry(modules[0]),
    lezRlnEntry: factEntry(modules[1]),
    rlnEntry: factEntry(modules[2]),
    membershipAllocEntry: factEntry(modules[3]),
    deliveryEntry: factEntry(modules[4]),
    blockchainEntry: factEntry(modules[5]),
    openmetricsEntry: factEntry(modules[6]),
    permissions: permissions,
    network: network,
    port: port,
    blendPort: blendPort,
    metricsPort: metricsPort,
    instances: instances,
    moduleHost: paths.moduleHost,
    storageLib: storageLib,
    lezRlnLib: lezRlnLib,
    rlnLib: rlnLib,
    membershipAllocLib: macLib,
    deliveryLib: deliveryLib,
    blockchainLib: bcLib,
    openmetricsLib: omLib,
    deployment: effectiveDeployment,
  )
