## The launcher's policy, evaluated with the Capability Authority's own policy
## code (`logos_core/authority/policy`): who may call the methods that only the
## operator's local CLI instance may have.
##
## - `blockchain_module`: every class of its `policy-classes.json` marked
##   `"remote": "never"` (`spend`, `keys`, `pow-mining`; G476). Nobody at all may have
##   those marked `"remote": "public"` (`public-read`, `public-send`; G1453): the node
##   serves no stranger.
## - `storage_module`: the administrative name methods, `storage.name_publish`
##   and `storage.name_stop_publishing`.
##
## No module of the node calls either contract, so a running node has no other
## consumer that could be refused: each request is put to the policy here.
##
## Environment: the `LCN_NODE_*` variables of the `lcn-node` wrapper.

import std/[json, os, sequtils, tables]
import results
import logos_sdk_common/commitment
import logos_sdk_common/iface/accept
import logos_core/authority/[facts, policy]
from logos_daemon/daemon_config_types import
  LcnAuthorityPolicy, LcnDaemonConfig, LcnDcPolicyKind, decode, encode
import ../src/[nodelib, ownchanges]

const OtherRuntime = "0b8f7c1e-5a1d-4c53-9a77-2f1f6f0d9e11"

dieName = "policy_check"

var checks = 0
template want(cond: bool, what: string) =
  inc checks
  if not cond:
    die(what)

proc env(name: string): string =
  result = getEnv(name)
  if result.len == 0:
    die(name & " is not set")

let
  paths = NodePaths(
    moduleHost: env("LCN_NODE_MODULE_HOST"),
    storagePackage: env("LCN_NODE_STORAGE_MODULE"),
    lezRlnPackage: env("LCN_NODE_LEZ_RLN_MODULE"),
    rlnPackage: env("LCN_NODE_RLN_MODULE"),
    membershipAllocPackage: env("LCN_NODE_MEMBERSHIP_ALLOC_MODULE"),
    deliveryPackage: env("LCN_NODE_DELIVERY_MODULE"),
    blockchainPackage: env("LCN_NODE_BLOCKCHAIN_MODULE"),
    openmetricsPackage: env("LCN_NODE_OPENMETRICS_MODULE"),
    blockchainDeployment: env("LCN_NODE_BLOCKCHAIN_DEPLOYMENT"),
    storageFetchCddl: env("LCN_NODE_STORAGE_FETCH_CDDL"),
    metricsSourceCddl: env("LCN_NODE_METRICS_SOURCE_CDDL"),
  )
  cfg = nodeConfig(paths)
  dc = decode(LcnDaemonConfig, cfg.bytes).valueOr:
    die("the configuration does not decode: " & error)

want(
  dc.policy.kind == LcnDcPolicyKind.Capability_authority, "the policy is not the CA's"
)
let
  ca = dc.policy.arm_Capability_authority
  bytes = encode(LcnAuthorityPolicy(source: ca.source, rules: ca.rules)).valueOr:
    die("the policy does not encode: " & error)
  loaded = loadPolicy(bytes).valueOr:
    die("the policy does not load: " & error)

# What the Runtime knows of the seven modules' instances and the CLI's.
let table = newSharedFacts("launcher-runtime")
const Modules = {
  StorageInstance: StorageModule,
  LezRlnInstance: LezRlnModule,
  RlnInstance: RlnModule,
  MembershipAllocInstance: MembershipAllocModule,
  DeliveryInstance: DeliveryModule,
  BlockchainInstance: BlockchainModule,
  OpenmetricsInstance: OpenmetricsModule,
  CliInstance: "logos_cli",
}
var consumers: seq[(string, FactsSnapshot)]
for (instance, module) in Modules:
  let f = InstanceFacts(module: module)
  table.putInstance(instance, f).expect(instance)
  table.putProvider("provider-" & instance, instance).expect(instance)
  consumers.add (instance, snapshot(instance, f))
# The same names at another Runtime: forwarded consumers (G415).
for name in [CliInstance, BlockchainInstance, "someone"]:
  consumers.add (name & " of another Runtime", forwarded(name, OtherRuntime))
var view: FactsView
view.refresh(table)

proc allowed(who: FactsSnapshot, s: ProviderAccessScope): bool =
  for r in loaded.rules:
    if r.kind == rkAllow and r.subject.matches(who) and
        r.allow.containsAny(toScope(s), view):
      return true

proc request(
    root: seq[byte],
    actions: openArray[PaActionKind],
    provider = "",
    access = Opt.none(RouteAccess),
): ProviderAccessScope =
  result.contract = commitment(root)
  for a in actions:
    result.actions.add PaAction(kind: a)
  if provider.len > 0:
    result.providers = Opt.some(@[ProviderAddress(provider: "provider-" & provider)])
  result.access = access

proc onlyMethod(root: seq[byte]): Opt[RouteAccess] =
  Opt.some(
    RouteAccess(
      methods: Opt.some(@[root]),
      publish_events: Opt.some(newSeq[seq[byte]]()),
      subscribe_events: Opt.some(newSeq[seq[byte]]()),
    )
  )

proc callers(
    what: string, contract: seq[byte], provider: string, m: seq[byte], its: seq[string]
) =
  ## `what` is called, and a route for it established, by `its` alone.
  for (name, who) in consumers:
    for action in [PaActionKind.Call, PaActionKind.Establish_route]:
      let
        got = allowed(who, request(contract, [action], provider, onlyMethod(m)))
        expected = name in its
      want(
        got == expected,
        what & ": " & $action & " is " & (if got: "allowed" else: "refused") & " to " &
          name,
      )

proc operatorOnly(what: string, contract: seq[byte], provider: string, m: seq[byte]) =
  callers(what, contract, provider, m, @[CliInstance])

proc declared(cddl: string, interfaces: openArray[string], name: string): seq[byte] =
  let
    model = acceptContractSet(readFile(cddl), interfaces).expect(cddl).primary.model
    decl = model.find(name).valueOr:
      die(cddl & " does not declare " & name)
  @(declarationRoot(model, decl))

let metricsDoc = readFile(paths.metricsSourceCddl)

proc discoverAlone(
    contract: string, root: seq[byte], file: string, interfaces: openArray[string], e: JsonNode
) =
  ## Nobody may use what the class `e` names on `contract`.
  let class = e["class"].getStr & " (" & contract & ")"
  for m in e["methods"].items:
    let its = declared(file, interfaces, m.getStr)
    callers(class & " " & m.getStr, root, BlockchainInstance, its, @[])
  for x in e["events"].items:
    let its = Opt.some(
      RouteAccess(
        methods: Opt.some(newSeq[seq[byte]]()),
        publish_events: Opt.some(newSeq[seq[byte]]()),
        subscribe_events: Opt.some(@[declared(file, interfaces, x.getStr)]),
      )
    )
    for (name, who) in consumers:
      for action in [PaActionKind.Subscribe_event, PaActionKind.Establish_route]:
        want(
          not allowed(who, request(root, [action], BlockchainInstance, its)),
          class & " " & x.getStr & ": " & $action & " is allowed to " & name,
        )

# blockchain_module: the never-remote classes, the public ones, and v4, which has none.
var never, public: seq[string]
block:
  let
    dir = paths.blockchainPackage / "share" / "logos-blockchain-module"
    doc = parseFile(dir / "policy-classes.json")
    contracts = blockchainContracts(dir).expect("policy-classes.json")
    documents = paths.metricsSourceCddl & contracts.filterIt(it.public).mapIt(it.path)
  for e in doc["classes"].items:
    if e["contract"].getStr == "v3":
      let v4 = dir / doc["contracts"]["v4"].getStr
      discoverAlone(
        "v4", cfg.blockchainV4, v4,
        implemented(readFile(v4), documents).mapIt(readFile(it)), e,
      )
    if not e.hasKey("remote"):
      continue
    let
      version = e["contract"].getStr
      file = dir / doc["contracts"][version].getStr
      interfaces = implemented(readFile(file), documents).mapIt(readFile(it))
      class = e["class"].getStr & " (" & version & ")"
    if e["remote"].getStr == "public":
      let its = cfg.blockchainPublic.filterIt(it[0] == version)
      want(its.len == 1, class & " is not on one of the module's interfaces")
      for (_, root) in its:
        discoverAlone(version, root, file, interfaces, e)
      public.add class
      echo "ok: ", class, ": nobody has it"
      continue
    let root =
      case version
      of "v3": cfg.blockchainV3
      of "v2": cfg.blockchainV2
      else: cfg.blockchainV1
    never.add class
    for m in e["methods"].items:
      operatorOnly(
        class & " " & m.getStr,
        root,
        BlockchainInstance,
        declared(file, interfaces, m.getStr),
      )
    echo "ok: ", class, ": ", e["methods"].len, " methods, the operator's CLI only"
want("pow-mining (v3)" in never, "pow-mining is not a never-remote class of v3")
want("spend (v3)" in never and "keys (v3)" in never, "spend or keys may be remote")
want(
  public ==
    @["public-read (blockchain_public_read)", "public-send (blockchain_public_send)"],
  "the public classes are " & $public,
)

# No consumer but the operator's has anything on blockchain's own contracts.
for (name, who) in consumers:
  for root in @[cfg.blockchainV4, cfg.blockchainV3, cfg.blockchainV2, cfg.blockchainV1] &
      cfg.blockchainPublic.mapIt(it[1]):
    want(
      allowed(who, request(root, [PaActionKind.Discover])) == (name == CliInstance),
      "discover on a blockchain contract: " & name,
    )
    # A request that leaves the access out asks for the whole contract.
    want(
      not allowed(who, request(root, [PaActionKind.Call], BlockchainInstance)),
      "the whole blockchain contract is granted to " & name,
    )
    # The operator's subscriptions are on v3 (G1453): with the right on v4 alone they
    # would open and stay silent.
    want(
      allowed(who, request(root, [PaActionKind.Publish_event], BlockchainInstance)) ==
        (name == BlockchainInstance and root in [cfg.blockchainV4, cfg.blockchainV3]),
      "publish-event on a blockchain contract: " & name,
    )
# The module may publish on v4 (G1453), and that shows nobody an event: no consumer may
# subscribe to one there, nor to one of the public interfaces.
var closed = 0
for c in moduleContracts(paths).expect("the modules' contracts"):
  let root = c.names.root
  if root != cfg.blockchainV4 and cfg.blockchainPublic.allIt(it[1] != root):
    continue
  for event, its in c.names.events:
    inc closed
    let access = Opt.some(
      RouteAccess(
        methods: Opt.some(newSeq[seq[byte]]()),
        publish_events: Opt.some(newSeq[seq[byte]]()),
        subscribe_events: Opt.some(@[its]),
      )
    )
    for (name, who) in consumers:
      want(
        not allowed(
          who, request(root, [PaActionKind.Subscribe_event], BlockchainInstance, access)
        ),
        event & " of " & c.name & " " & c.version & " is open to " & name,
      )
want(closed > 0, "no event of blockchain's v4 is asked for")
echo "ok: nobody may subscribe on v4 or a public interface, ", closed, " names of events"
echo "ok: blockchain's contracts are granted to the operator's CLI alone, by class, and " &
  "v4 and the public interfaces for discover only"

# storage_module: the administrative name methods.
let storageDocs = [readFile(paths.storageFetchCddl), metricsDoc]
for m in ["storage.name_publish", "storage.name_stop_publishing"]:
  operatorOnly(
    m,
    cfg.storagePrimary,
    StorageInstance,
    declared(paths.storagePackage / "storage_module.cddl", storageDocs, m),
  )
  echo "ok: ", m, ": the operator's CLI only"

# lcn.metrics_source: openmetrics may call it on blockchain, storage and delivery, the
# operator's CLI on the last two.
for (name, who) in consumers:
  for target in [BlockchainInstance, StorageInstance, DeliveryInstance, RlnInstance]:
    want(
      allowed(who, request(cfg.metricsSource, [PaActionKind.Call], target)) ==
        (
          (name == OpenmetricsInstance and target != RlnInstance) or
          (name == CliInstance and target in [StorageInstance, DeliveryInstance])
        ),
      "lcn.metrics_source of " & target & ": " & name,
    )
echo "ok: lcn.metrics_source is openmetrics's on blockchain, storage and delivery, and " &
  "the operator's CLI's on storage and delivery"

# lcn.storage_fetch: a rule on storage's own contract does not cover it.
for (name, who) in consumers:
  for action in [PaActionKind.Call, PaActionKind.Subscribe_event]:
    want(
      allowed(who, request(cfg.storageFetch, [action], StorageInstance)) ==
        (name == CliInstance),
      "lcn.storage_fetch of storage: " & $action & ": " & name,
    )
echo "ok: lcn.storage_fetch of storage is the operator's CLI's alone"

# Storage publishes the interface's event. Without its rule nobody gets the event, and
# nothing reports an error.
for (name, who) in consumers:
  want(
    allowed(
      who, request(cfg.storageFetch, [PaActionKind.Publish_event], StorageInstance)
    ) == (name == StorageInstance),
    "lcn.storage_fetch of storage: publish-event: " & name,
  )
echo "ok: storage alone may publish the events of lcn.storage_fetch"

# [LR-C1] Testnet v0.4 RLN & Delivery config parity (matches logos-delivery-module v0.4.2 rln_presets.cpp).
import logos_sdk_common/cbor/decode as cborDec
proc mapField(v: CborValue, key: string): CborValue =
  doAssert v.kind == ckMap
  for e in v.entries:
    if e.key.kind == ckText and e.key.text == key:
      return e.value
  raise newException(KeyError, "missing CBOR map key: " & key)

let rlnTn = cborDec.decodeCbor(rlnConfigCbor(network = npTestnet04)).get()
let delTn = cborDec.decodeCbor(deliveryConfigCbor(network = npTestnet04)).get()
want(rlnTn.mapField("epoch_size_sec").uint == 600'u64, "testnet rln epoch_size_sec != 600")
want(rlnTn.mapField("rate_limit").uint == 600'u64, "testnet rln rate_limit != 600")
let rlnRegs = rlnTn.mapField("registries")
want(rlnRegs.kind == ckArray and rlnRegs.items.len == 2, "testnet rln registries must list relay + mix")
want(rlnRegs.items[0].mapField("registry_id").text == TestnetRlnRelayRegistryId, "testnet rln relay registry_id mismatch")
want(rlnRegs.items[0].mapField("epoch_size_sec").uint == 600'u64, "testnet rln relay epoch_size_sec != 600")
want(rlnRegs.items[1].mapField("registry_id").text == TestnetRlnMixRegistryId, "testnet rln mix registry_id mismatch")
want(rlnRegs.items[1].mapField("epoch_size_sec").uint == 10'u64, "testnet rln mix epoch_size_sec != 10")
want(rlnRegs.items[1].mapField("max_epoch_gap").uint == 3'u64, "testnet rln mix max_epoch_gap != 3")
let delRln = delTn.mapField("rln")
let delMix = delTn.mapField("mix_rln")
want(delRln.mapField("registry_id").text == TestnetRlnRelayRegistryId, "testnet delivery rln registry_id mismatch")
want(delRln.mapField("rln_identifier").text == TestnetRlnRelayId, "testnet delivery rln_identifier mismatch")
want(delRln.mapField("epoch_size_sec").uint == 600'u64, "testnet delivery rln epoch_size_sec != 600")
want(delMix.mapField("registry_id").text == TestnetRlnMixRegistryId, "testnet delivery mix_rln registry_id mismatch")
want(delMix.mapField("metadata_topic").text == "/mix/1/metadata/proto", "testnet delivery mix_rln metadata_topic mismatch")
echo "ok: testnet-0.4 RLN & Delivery config parity (relay + mix registries, epochs, rate_limit, metadata_topic)"
echo "policy_check: PASS (", checks, " checks)"
