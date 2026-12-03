## The launcher's policy, evaluated with the Capability Authority's own policy
## code (`logos_core/authority/policy`): who may call the methods that only the
## operator's local CLI instance may have.
##
## - `blockchain_module`: every class of its `policy-classes.json` marked
##   `"remote": "never"` (`spend`, `keys`, `pow-mining`; G476).
## - `storage_module`: the administrative name methods, `storage.name_publish`
##   and `storage.name_stop_publishing`.
##
## No module of the node calls either contract, so a running node has no other
## consumer that could be refused: each request is put to the policy here.
##
## Environment: the `LCN_NODE_*` variables of the `lcn-node` wrapper.

import std/[json, os]
import results
import logos_sdk_common/commitment
import logos_sdk_common/iface/accept
import logos_core/authority/[facts, policy]
from logos_daemon/daemon_config_types import
  LcnAuthorityPolicy, LcnDaemonConfig, LcnDcPolicyKind, decode, encode
import ../src/nodelib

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
    blockchainPolicyClasses: env("LCN_NODE_BLOCKCHAIN_POLICY_CLASSES"),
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

proc operatorOnly(what: string, contract: seq[byte], provider: string, m: seq[byte]) =
  ## `what` is called, and a route for it established, by `lcn_call` alone.
  for (name, who) in consumers:
    for action in [PaActionKind.Call, PaActionKind.Establish_route]:
      let
        got = allowed(who, request(contract, [action], provider, onlyMethod(m)))
        expected = name == CliInstance
      want(
        got == expected,
        what & ": " & $action & " is " & (if got: "allowed" else: "refused") & " to " &
          name,
      )

proc declared(cddl: string, interfaces: openArray[string], name: string): seq[byte] =
  let
    model = acceptContractSet(readFile(cddl), interfaces).expect(cddl).primary.model
    decl = model.find(name).valueOr:
      die(cddl & " does not declare " & name)
  @(declarationRoot(model, decl))

let metricsDoc = readFile(paths.metricsSourceCddl)

# blockchain_module: the never-remote classes.
var never: seq[string]
block:
  let
    dir = parentDir(paths.blockchainPolicyClasses)
    doc = parseFile(paths.blockchainPolicyClasses)
  for e in doc["classes"].items:
    if not e.hasKey("remote"):
      continue
    let
      version = e["contract"].getStr
      file = dir / doc["contracts"][version].getStr
      interfaces =
        if version == "v3":
          @[metricsDoc]
        else:
          @[]
      root =
        case version
        of "v3": cfg.blockchainV3
        of "v2": cfg.blockchainV2
        else: cfg.blockchainV1
      class = e["class"].getStr & " (" & version & ")"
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

# No consumer but the operator's has anything on blockchain's own contracts.
for (name, who) in consumers:
  for root in [cfg.blockchainV3, cfg.blockchainV2, cfg.blockchainV1]:
    want(
      allowed(who, request(root, [PaActionKind.Discover])) == (name == CliInstance),
      "discover on a blockchain contract: " & name,
    )
    # A request that leaves the access out asks for the whole contract.
    want(
      not allowed(who, request(root, [PaActionKind.Call], BlockchainInstance)),
      "the whole blockchain contract is granted to " & name,
    )
echo "ok: blockchain's contracts are granted to the operator's CLI alone, by class"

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

# lcn.metrics_source: openmetrics may call it where it did, and nowhere else.
for (name, who) in consumers:
  for target in [BlockchainInstance, StorageInstance, DeliveryInstance, RlnInstance]:
    want(
      allowed(who, request(cfg.metricsSource, [PaActionKind.Call], target)) ==
        (name == OpenmetricsInstance and target != RlnInstance),
      "lcn.metrics_source of " & target & ": " & name,
    )
echo "ok: lcn.metrics_source is openmetrics's on blockchain, storage and delivery"
echo "policy_check: PASS (", checks, " checks)"
