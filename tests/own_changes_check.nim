## The operator's own rules and settings (`src/ownchanges.nim`, G1426), without a
## node: what a line gives in this build, what is wrong with a line, and the way back
## from a deny rule to a line. `logosctl` runs each command on a file of its own.
##
## Environment: the `LCN_NODE_*` variables of the `lcn-node` wrapper.

import std/[os, osproc, posix, sequtils, streams, strutils, tables, tempfiles]
import results
import logos_sdk_common/cbor
import logos_sdk_common/commitment
import logos_core/authority/[facts, policy]
from logos_core/authority/scopes import sortSet
from logos_daemon/daemon_config_types import
  LcnAuthorityPolicy, LcnApRule, LcnDaemonConfig, decode, encode, toCbor
from logos_daemon/ctlhelpers import canonicalPolicyCbor
import ../src/[nodelib, ownchanges, ownsettings]

dieName = "own_changes_check"

var checks, failed = 0
template want(cond: bool, what: string) =
  inc checks
  if not cond:
    inc failed
    stderr.writeLine("own_changes_check: " & what)

proc env(name: string): string =
  result = getEnv(name)
  if result.len == 0:
    die(name & " is not set")

let paths = NodePaths(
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
let logosctl = env("LCN_NODE_LOGOSCTL")
let dir = createTempDir("lcn-own-", "")

var present = defaultInstanceNames()
present.storage = "storage_g3"
present.blockchain = "blockchain_g2"
let contracts = moduleContracts(paths).valueOr:
  die("the contracts cannot be read: " & error)
let names = NodeNames(instances: namedInstances(present), contracts: contracts)

proc run(args: seq[string]): (int, string) =
  let p = startProcess(logosctl, args = args, options = {poStdErrToStdOut})
  let text = p.outputStream.readAll()
  (p.waitForExit(), text)

proc rulesOf(line: string, table = names): seq[CborValue] =
  ## The rules that a line gives; the line has to be right.
  let m = meaningOf(line, table)
  want(m.faults.len == 0, "\"" & line & "\" is refused: " & m.faults.join("; "))
  for i, command in m.commands:
    let file = dir / "policy.cbor"
    let empty = encode(LcnAuthorityPolicy(source: "check", rules: @[])).valueOr:
      die(error)
    writeMode(file, cast[string](empty), 0o600)
    # A session of its own: a `logosctl` that read no `--file` would ask the one of
    # whoever runs this.
    let (code, text) =
      run(@["--session-dir=" & dir / "none", "--json"] & command & @["--file=" & file])
    want(
      code == 0, "\"" & line & "\": logosctl refuses " & command.join(" ") & ": " & text
    )
    if code != 0:
      continue
    let policy = decode(LcnAuthorityPolicy, readBytes(file)).valueOr:
      die(error)
    want(
      policy.rules.len == 1, "\"" & line & "\" gives " & $policy.rules.len & " rules"
    )
    result.add(canonicalPolicyCbor(toCbor(policy.rules[0])))

proc faults(line: string): string =
  meaningOf(line, names).faults.join("; ")

proc refused(line, why: string) =
  let f = faults(line)
  want(
    f.len > 0 and why in f,
    "\"" & line & "\" should be refused with \"" & why & "\", not \"" & f & "\"",
  )

# The contracts and their versions ---------------------------------------------------------

want(
  names.contracts.filterIt(it.name == BlockchainModule).mapIt(it.version) ==
    @["v4", "v3", "v2", "v1"],
  "the versions of blockchain_module are not v4, v3, v2 and v1",
)
let cfg = nodeConfig(paths)
for (name, root) in {
  StorageModule: cfg.storagePrimary,
  LezRlnModule: cfg.lezRlnPrimary,
  RlnModule: cfg.rlnPrimary,
  MembershipAllocModule: cfg.membershipAllocPrimary,
  DeliveryModule: cfg.deliveryPrimary,
  BlockchainModule: cfg.blockchainV4,
  OpenmetricsModule: cfg.openmetricsPrimary,
  "lcn.storage_fetch": cfg.storageFetch,
  "lcn.metrics_source": cfg.metricsSource,
}.toSeq & cfg.blockchainPublic:
  want(
    names.contracts.filterIt(it.name == name)[0].names.root == root,
    name & " is not the contract that the configuration has",
  )

# Names of instances -----------------------------------------------------------------------

const Deny = "policy add-rule --kind deny --subject-instance lcn_call --action call "
let onStorage = rulesOf(Deny & "--contract storage_module --provider storage_g3")
for word in ["storage", "storage_g2"]:
  want(
    rulesOf(Deny & "--contract storage_module --provider " & word) == onStorage,
    word & " does not mean storage_g3",
  )
  want(
    rulesOf(Deny & "--contract storage_module --provider-instance " & word) == onStorage,
    "--provider-instance " & word & " does not mean storage_g3",
  )
want(
  meaningOf(Deny & "--contract storage_module --provider storage", names).renamed ==
    @[("storage", "storage_g3")],
  "the present name is not said",
)
for option in ["--subject-instance", "--target-instance"]:
  # An allow: `logosctl` takes only modules as the targets of a deny here.
  let line =
    "policy add-rule --kind allow --scope runtime-control --method stop_module " &
    (if option == "--subject-instance": "" else: "--subject-any ") & option & " "
  want(
    rulesOf(line & "storage_g2") == rulesOf(line & "storage_g3"),
    option & " storage_g2 does not mean storage_g3",
  )
want(
  rulesOf(
    "policy add-rule --kind issue --subject-instance lcn_call --recipient-instance " &
      "blockchain --ttl 1h --contract storage_module --action call --provider storage"
  ) ==
    rulesOf(
      "policy add-rule --kind issue --subject-instance lcn_call --recipient-instance " &
        "blockchain_g2 --ttl 1h --contract storage_module --action call --provider storage_g3"
    ),
  "--recipient-instance blockchain does not mean blockchain_g2",
)
# A value that only looks like an instance stays as it is.
want(
  meaningOf("daemon config module-config blockchain --set log.level=storage", names).commands ==
    @[
      @["daemon", "config", "module-config", "blockchain_g2", "--set=log.level=storage"]
    ],
  "a setting's value was read as an instance",
)
refused(
  Deny & "--contract storage_module --provider storage_g9", "there is no storage_g9 yet"
)
refused(Deny & "--contract storage_module --provider storage_g03", "has no instance")
refused(
  Deny & "--contract storage_module --provider storge", "has no instance \"storge\""
)
refused(
  "policy add-rule --kind deny --subject-instance storage_gx --action call --contract " &
    "storage_module",
  "has no instance",
)
refused("daemon config module-config storge --set log.level=warn", "has no instance")
refused("daemon config module-config logosctl --set a=b", "no configuration")

# What a line can be wrong about -----------------------------------------------------------

refused(Deny & "--contract storage_modul", "has no contract \"storage_modul\"")
refused(Deny & "--contract blockchain_module:v7", "has no blockchain_module:v7")
refused(Deny & "--contract storage_module:v2", "one version")
refused(
  Deny & "--contract storage_module --method upload_fil", "has no method \"upload_fil\""
)
refused(
  Deny & "--contract storage_module --method collect_metrics",
  "belongs to the interface",
)
refused(
  "policy add-rule --kind deny --subject-any --action subscribe-event --contract " &
    "storage_module --event nothing",
  "has no event \"nothing\"",
)
refused(
  Deny & "--contract rln_module --provider storage",
  "storage_g3 does not provide rln_module",
)
refused(Deny & "--contract storage_module --provider lcn_call", "does not provide")
refused(Deny & "--contract storage_module --provider-package x", "matches nothing")
for (option, list) in {
  "provider-package": "a.one,b.two",
  "subject-signer": "ab".repeat(48) & "," & "cd".repeat(48),
}:
  let m = meaningOf(Deny & "--contract storage_module --" & option & " " & list, names)
  want(m.faults.len == 1, "one fault for a list: " & m.faults.join("; "))
refused(
  "policy add-rule --kind deny --subject-signer " & "00".repeat(32) &
    " --action call --contract storage_module",
  "matches nothing",
)
refused(
  "policy add-rule --kind deny --subject-module storage_modul --action call --contract " &
    "storage_module",
  "no module \"storage_modul\"",
)
refused(
  Deny & "--contract " & hexOf(cfg.storagePrimary), "write --contract storage_module"
)
let upload =
  names.contracts.filterIt(it.name == StorageModule)[0].names.methods["upload_file"]
refused(
  Deny & "--contract storage_module --method " & hexOf(upload),
  "write --method upload_file",
)
refused(Deny & "--contract @x.cddl", "not a file")
refused(Deny & "--contract storage_module --interface x.cddl", "leave --interface out")
refused(Deny & "--contract storage_module --file x", "no place in this file")
refused(
  Deny & "--contract storage_module --merge-into-existing", "no place in this file"
)
refused("policy add-rule @rule.cbor", "written as options")
refused("policy remove-rule --index 1", "nothing else")
refused("--json " & Deny & "--contract storage_module", "nothing else")
refused(
  "policy add-rule --kind deny --subject-instance 'lcn_call' --action call", "quotes"
)
refused("daemon config module-config blockchain", "it sets nothing")
refused("daemon config module-config blockchain @x", "a file has no place")
refused("daemon config module-config blockchain --json-file x", "no place in this file")
refused("daemon config module-config blockchain --remove", "no place in this file")
refused("daemon config module-config blockchain --patch-json {", "--patch-json")
want(
  "matches nothing" notin
    faults(
      "policy add-rule --kind allow --subject-instance logosctl --scope remote-trust " &
        "--action provision --remote-runtime 0b8f7c1e-5a1d-4c53-9a77-2f1f6f0d9e11"
    ),
  "a Runtime id was refused",
)

# Versions of a contract -------------------------------------------------------------------

proc commandsOf(line: string): int =
  meaningOf(line, names).commands.len

want(
  commandsOf(Deny & "--contract blockchain_module") == 4,
  "a deny without a version is not a rule for each version",
)
let balance = meaningOf(Deny & "--contract blockchain_module --method balance", names)
want(
  balance.faults.len == 0 and balance.commands.len == 3 and
    balance.notes.anyIt("v1" in it),
  "a deny on a method that v1 lacks: " & $balance,
)
want(
  commandsOf(Deny & "--contract blockchain_module:v2") == 1,
  "a deny on one version is more than one rule",
)
want(
  meaningOf(Deny & "--contract blockchain_module:v2", names).notes.anyIt(
    "stay open" in it
  ),
  "nothing says which versions a deny on v2 leaves open",
)
const Allow = "policy add-rule --subject-instance storage --action call "
let allow = meaningOf(Allow & "--contract blockchain_module --method node_info", names)
want(
  allow.commands.len == 1 and allow.current == BlockchainModule and
    rulesOf(Allow & "--contract blockchain_module --method node_info") ==
    rulesOf(Allow & "--contract blockchain_module:v4 --method node_info"),
  "an allow without a version is not for the current one",
)
want(
  meaningOf(Allow & "--contract blockchain_module:v4 --method node_info", names).current ==
    "",
  "an allow for v4 moves with the contract",
)
refused(Allow & "--contract blockchain_module --method nothing", "has no method")
want(
  rulesOf(Allow & "--contract blockchain_module --include-extends").len == 1,
  "--include-extends of an allow is refused",
)

# The build from before had v3, and none of the public interfaces.
var before = names
before.contracts.keepItIf(
  it.version != "v4" and it.name notin cfg.blockchainPublic.mapIt(it[0])
)
let moved = allow.movedTo(before, names).get("")
want(
  "it allows blockchain_module:v4 now, and allowed blockchain_module:v3" in moved and
    "write --contract blockchain_module:v3" in moved,
  "an allow that moves: " & moved,
)
want(
  "which this build does not have" in allow.movedTo(names, before).get(""),
  "an allow for a version that is gone",
)
want(allow.movedTo(names, names).isNone, "an allow that stays is named")
block:
  var gone = names
  gone.unread = @[BlockchainModule]
  want(
    "is not known" in allow.movedTo(gone, names).get(""),
    "an allow whose earlier package is gone is not named",
  )
want(
  meaningOf(Allow & "--contract blockchain_module:v2 --method node_info", names)
    .movedTo(before, names).isNone,
  "an allow for v2 is said to move",
)

# Rules written for a build whose blockchain_module had v3 ---------------------------------

proc mayCall(
    instance, module: string, own: seq[CborValue], contract, `method`: seq[byte]
): bool =
  ## Whether the node's rules, with `own` beside them, let `instance` call `method`: asked
  ## of the Capability Authority's own code, where a deny that matches is final.
  let dc = decode(LcnDaemonConfig, cfg.bytes).expect("the configuration")
  var rules = dc.policy.arm_Capability_authority.rules
  for x in own:
    rules.add(decode(LcnApRule, encodeCbor(x)).expect("a rule"))
  sortSet(rules)
  let policy = loadPolicy(
      encode(LcnAuthorityPolicy(source: "check", rules: rules)).expect("the policy")
    )
    .expect("the policy")
  let facts = newSharedFacts("check-runtime")
  let subject = InstanceFacts(module: module)
  facts.putInstance(instance, subject).expect(instance)
  facts.putInstance(BlockchainInstance, InstanceFacts(module: BlockchainModule)).expect(
    BlockchainInstance
  )
  facts.putProvider("provider", BlockchainInstance).expect("provider")
  var view: FactsView
  view.refresh(facts)
  let asked = toScope(
    ProviderAccessScope(
      contract: commitment(contract),
      actions: @[PaAction(kind: PaActionKind.Call)],
      providers: Opt.some(@[ProviderAddress(provider: "provider")]),
      access: Opt.some(RouteAccess(methods: Opt.some(@[`method`]))),
    )
  )
  for rule in policy.rules:
    if rule.kind in {rkAllow, rkDeny} and rule.subject.matches(snapshot(instance, subject)):
      if rule.kind == rkDeny and rule.deny.containsAny(asked, view, deny = true):
        return false
      if rule.kind == rkAllow and rule.allow.containsAny(asked, view):
        result = true

proc cliMayCall(own: seq[CborValue], contract, `method`: seq[byte]): bool =
  mayCall(CliInstance, "logos_cli", own, contract, `method`)

block:
  let versions = names.contracts.filterIt(it.name == BlockchainModule)
  proc open(own: seq[CborValue], name: string): string =
    ## The versions on which the CLI may call `name`.
    versions
    .filterIt(
      name in it.names.methods and cliMayCall(own, it.names.root, it.names.methods[name])
    )
    .mapIt(it.version)
    .join(" ")

  want(open(@[], "balance") == "v3 v2", "balance is open on " & open(@[], "balance"))
  for (line, name, left) in [
    # Without a version for all of them; then v3 alone, which the CLI's calls ask for.
    (Deny & "--contract blockchain_module", "balance", ""),
    (Deny & "--contract blockchain_module --method balance", "balance", ""),
    (Deny & "--contract blockchain_module --method balance", "node_info", "v3 v2 v1"),
    (Deny & "--contract blockchain_module:v3 --method transfer_funds", "transfer_funds", "v2"),
    (Deny & "--contract blockchain_module:v3", "pow_start_mining", ""),
  ]:
    let (then, now) = (rulesOf(line, before), rulesOf(line))
    want(then.len > 0 and then.allIt(it in now), line & " does not give the rules it gave")
    for (what, rules) in {"a line of today": now, "a rule from before": then}:
      want(
        open(rules, name) == left,
        line & ", " & what & ": " & name & " is open on " & open(rules, name),
      )
    # What a build with v3 wrote into the policy comes back as the line it was.
    for rule in then:
      let its = lineOf(rule, names.contracts).expect(line)
      want(its.version != "v4" and rulesOf(its.text) == @[rule], line & " became " & its.text)
  # A call or a subscription without --contract: v3, for its own names alone.
  for (name, event, wanted) in [
    ("node_info", false, "v3"),
    ("blockchain.node_info", false, "v3"),
    ("chain_progress", true, "v3"),
    ("chain_progress_event", true, "v3"),
    ("chain_progress", false, "none"),
    ("collect_metrics", false, "none"),
    ("transaction_terms", false, "none"),
    ("chain_moved_event", true, "none"),
    ("nothing", false, "none"),
  ]:
    let its = operatorsVersion(names.contracts, name, event)
    let got = if its.isSome: its.get.version else: "none"
    want(got == wanted, name & " is asked for on " & got)
    # And there the operator's CLI may call it.
    if its.isSome and not event:
      want(
        cliMayCall(@[], its.get.names.root, its.get.names.methods[name]),
        "the CLI may not call " & name,
      )
  # An own allow moves to v4, away from a deny for v3 alone. That one is named with it.
  const DenyStorage = "policy add-rule --kind deny --subject-instance storage --action call "
  let whole = Allow & "--contract blockchain_module"
  let own = names.instances.filterIt(it.base == StorageInstance)[0].present
  proc open(deny: string, side: NodeNames): string =
    versions
    .filterIt(
      mayCall(
        own,
        StorageModule,
        rulesOf(whole, side) & rulesOf(deny, side),
        it.names.root,
        it.names.methods["node_info"],
      )
    )
    .mapIt(it.version)
    .join(" ")
  for (deny, then, now, named) in [
    (DenyStorage & "--contract blockchain_module --method node_info", "", "", false),
    (DenyStorage & "--contract blockchain_module:v3 --method node_info", "", "v4", true),
    (DenyStorage & "--contract blockchain_module:v3", "", "v4", true),
    (DenyStorage & "--contract blockchain_module:v3 --method balance", "v3", "v4", true),
    (DenyStorage & "--contract blockchain_module:v2 --method node_info", "v3", "v4", false),
    (Deny & "--contract blockchain_module:v3 --method node_info", "v3", "v4", false),
    ("policy add-rule --kind deny --subject-any --action call --contract " &
      "blockchain_module:v3 --method node_info", "", "v4", true),
  ]:
    want(open(deny, before) == then, deny & ": open before on " & open(deny, before))
    want(open(deny, names) == now, deny & ": open now on " & open(deny, names))
    let its = meaningOf(deny, names)
    want(
      its.leftBy(meaningOf(whole, names), before, names) == named,
      deny & (if named: " is not named" else: " is named"),
    )
    want(not its.leftBy(meaningOf(whole, names), names, names), deny & ": nothing moved")
  for (deny, named) in {
    "--method balance": false, "--method blockchain.node_info": true, "": true
  }:
    want(
      meaningOf(DenyStorage & "--contract blockchain_module:v3 " & deny, names).leftBy(
        allow, before, names
      ) == named,
      "beside an allow for node_info, a deny with " & deny,
    )
  # The two ways out that the message names, as a person copies them into the line.
  let current = names.versions(BlockchainModule)[0].called
  want(current == "blockchain_module:v4", "the message names " & current)
  for contract in [current, BlockchainModule]:
    let line = DenyStorage & "--contract " & contract & " --method node_info"
    let its = meaningOf(line, names)
    want(its.wrong.len == 0, line & " is refused: " & $its.wrong.mapIt(it.text))
    want(open(line, names) == "", line & " leaves it open on " & open(line, names))
    want(not its.leftBy(meaningOf(whole, names), before, names), line & " is named")
  # Once such a line is there, the one for v3 is not named any more.
  const DenyEvent =
    "policy add-rule --kind deny --subject-instance storage --action subscribe-event "
  for (deny, other, repeats) in [
    ("v3 --method node_info", ":v4 --method node_info", true),
    ("v3 --method node_info", " --method node_info", true),
    ("v3 --method node_info", ":v3 --method node_info", false),
    ("v3 --method node_info", ":v2 --method node_info", false),
    ("v3 --method node_info", ":v4 --method time_info", false),
    ("v3 --method node_info", ":v4 --method node_info --provider-instance blockchain", false),
    ("v3 --event chain_progress", ":v4 --event chain_progress", true),
    ("v3 --event chain_progress", ":v4 --event new_block", false),
  ]:
    let start = if "--event" in deny: DenyEvent else: DenyStorage
    let its = [deny, other].mapIt(
      meaningOf(
        start & "--contract blockchain_module" & (if it == deny: ":" else: "") & it, names
      )
    )
    for x in its:
      want(x.wrong.len == 0, deny & " and " & other & ": " & $x.wrong.mapIt(it.text))
    want(
      its[0].repeatedIn(its, meaningOf(whole, names), names) == repeats,
      "a deny for " & deny & " beside one for blockchain_module" & other,
    )
  # An issue rule gives to others than its subject, so each such deny is named with it.
  let issue = meaningOf(
    "policy add-rule --kind issue --subject-instance lcn_call --recipient-instance " &
      "storage --ttl 10m --action call --contract blockchain_module",
    names,
  )
  want(issue.wrong.len == 0, "the issue line: " & $issue.wrong.mapIt(it.text))
  for (version, named) in {"v3": true, "v2": false, "v4": false}:
    want(
      meaningOf(DenyStorage & "--contract blockchain_module:" & version, names).leftBy(
        issue, before, names
      ) == named,
      "beside an issue rule, a deny for " & version,
    )
  # A deny has its one version by name: this file takes no root and no whole rule.
  let v3 = contracts.filterIt(it.called == "blockchain_module:v3")[0].names.root
  for line in [DenyStorage & "--contract " & hexOf(v3), KeptRule & " a0"]:
    want(meaningOf(line, names).wrong.len > 0, line & " has a place in the file")
  let kept = Allow & "--contract blockchain_module:v3 --method node_info"
  want(
    not meaningOf(DenyStorage & "--contract blockchain_module:v3", names).leftBy(
      meaningOf(kept, names), before, names
    ),
    "a deny beside an allow that stays is named",
  )
  want(rulesOf(kept, before) == rulesOf(kept), "an allow for v3 is another rule now")

# What hides from lcn-node that the node is ready ------------------------------------------

for (line, state, control) in [
  (Deny & "--contract delivery_module --method node_state", true, false),
  (Deny & "--contract delivery_module", true, false),
  (Deny & "--contract delivery_module --method send", false, false),
  (Deny & "--contract storage_module", false, false),
  (
    "policy add-rule --kind deny --subject-instance lcn_call --action establish-route " &
      "--contract delivery_module",
    true,
    false,
  ),
  (
    "policy add-rule --kind deny --subject-instance lcn_call --action subscribe-event " &
      "--contract delivery_module",
    false,
    false,
  ),
  (
    "policy add-rule --kind deny --subject-instance logosctl --scope runtime-control " &
      "--method list_modules",
    false,
    true,
  ),
  (
    "policy add-rule --kind deny --subject-any --scope runtime-control --method stop_module",
    false, false,
  ),
  # One of several subjects.
  (
    "policy add-rule --kind deny --subject-instance lcn_call,storage --action call " &
      "--contract delivery_module",
    true,
    false,
  ),
  (
    "policy add-rule --kind deny --subject-module rln_module,logosctl " &
      "--scope runtime-control --method list_modules",
    false,
    true,
  ),
]:
  let m = meaningOf(line, names)
  want(m.faults.len == 0, line & ": " & m.faults.join("; "))
  want(
    m.deliveryState == state and m.control == control,
    line & ": hinders the start wrongly",
  )

# What the start names as control of the Runtime, also for one of several subjects.
for (line, control) in {
  "policy add-rule --subject-instance logosctl --scope runtime-control": true,
  "policy add-rule --subject-instance logosctl,storage --scope runtime-control": true,
  "policy add-rule --subject-module rln_module,logosctl --scope runtime-control": true,
  "policy add-rule --subject-instance storage,rln --scope runtime-control": false,
}:
  let m = meaningOf(line, names)
  want(m.faults.len == 0, line & ": " & m.faults.join("; "))
  want(m.forControl == control, line & ": wrongly told as control of the Runtime")

# From a rule back to a line ---------------------------------------------------------------

var back = 0
for line in [
  Deny & "--contract storage_module",
  Deny &
    "--contract storage_module --method upload_file,storage.upload_init --provider storage",
  Deny & "--contract blockchain_module:v2 --method node_info --deny-code consumer-denied",
  Deny & "--contract blockchain_module",
  Deny & "--contract lcn.metrics_source --provider storage,delivery",
  Deny & "--contract runtime-control",
  "policy add-rule --kind deny --subject-any --action discover --contract storage_module",
  "policy add-rule --kind deny --subject-any --action establish-route,call " &
    "--contract storage_module --provider-module storage_module",
  "policy add-rule --kind deny --subject-module blockchain_module,delivery_module " &
    "--action subscribe-event --contract blockchain_module:v3",
  "policy add-rule --kind deny --subject-any --scope runtime-control --method list_modules",
  "policy add-rule --kind deny --subject-instance lcn_call --scope runtime-control " &
    "--method stop_module,start_module --target-module storage_module",
  "policy add-rule --subject-instance lcn_call --scope runtime-control " &
    "--method stop_module --target-instance storage",
  "policy add-rule --kind deny --subject-instance logosctl --scope module-execution " &
    "--action stop --target-module storage_module",
  "policy add-rule --kind deny --subject-any --scope module-execution --action start " &
    "--target-any",
  "policy add-rule --kind deny --subject-any --scope remote-trust --action provision " &
    "--remote-runtime 0b8f7c1e-5a1d-4c53-9a77-2f1f6f0d9e11 --profile logos.remote.quic",
  "policy add-rule --subject-instance storage --action call --contract " &
    "blockchain_module --method node_info --provider blockchain",
  "policy add-rule --kind issue --subject-instance lcn_call --recipient-any --ttl 10m " &
    "--action call --contract storage_module --provider storage",
  "policy add-rule --kind revoke --subject-instance lcn_call --target-instance storage",
  "policy add-rule --kind inspect --subject-instance lcn_call --inspect-grants " &
    "--inspect-audit --target-any",
]:
  for rule in rulesOf(line):
    let its = lineOf(rule, names.contracts).valueOr:
      die(
        "\"" & line & "\": no line gives this rule again: " & error & "\n" & toDiag(
          rule
        )
      )
    want(
      rulesOf(its.text) == @[rule],
      "\"" & line & "\" came back as \"" & its.text & "\", which gives another rule",
    )
    inc back
for line in [
  Deny & "--contract blockchain_module:v2",
  Deny & "--contract blockchain_module:v2 --method node_info",
]:
  let its = lineOf(rulesOf(line)[0], names.contracts).get
  want(
    its.module == BlockchainModule and its.version == "v2" and
      rulesOf(its.inVersion("blockchain_module:v1")) ==
      rulesOf(line.replace(":v2", ":v1")) and
      rulesOf(its.inVersion("blockchain_module")).len == 4,
    "another version of " & line,
  )
let withPermission = rulesOf(
  "policy add-rule --kind deny --subject-any --scope module-execution --action start " &
    "--target-any --host-ambient"
)
want(
  lineOf(withPermission[0], names.contracts).isErr or
    rulesOf(lineOf(withPermission[0], names.contracts).get.text) != withPermission,
  "a permission that a line cannot hold was left out in silence",
)

# The text ---------------------------------------------------------------------------------

want(ownLines(NewOwnChanges).len == 0, "the new file holds a line")
let lines = ownLines("a b\n# c\n\n  d  \r\n" & TakenMark & ", now\ne\nf\n\ng\n")
want(
  lines.mapIt((it.number, it.text, it.taken)) ==
    @[
      (1, "a b", false),
      (4, "d", false),
      (6, "e", true),
      (7, "f", true),
      (9, "g", false),
    ],
  "the lines are read as " & $lines,
)
for (before, after) in {
  "": "y\n\n",
  "x": "x\n\ny\n\n",
  "x\n": "x\n\ny\n\n",
  "x\r\n": "x\r\n\ny\n\n",
  "x\n\n": "x\n\ny\n\n",
}:
  want(
    appended(before, "y\n") == after,
    "what is there does not stay as it is: " & escape(appended(before, "y\n")),
  )
want(
  ownLines(appended("a\n", TakenMark & "\nb\n") & "c\n").mapIt(it.taken) ==
    @[false, true, false],
  "a line that somebody appends counts as lcn-node's",
)
want(
  ownLines(TakenMark & "\n# a remark\nb\n\n# mine\nc\n").mapIt(it.taken) ==
    @[true, false],
  "a remark of lcn-node's ends its own block",
)
for (text, shown) in {
  "daemon config module-config blockchain --set a.b=secret --set=c=secret":
    "daemon config module-config blockchain --set a.b=… --set=c=…",
  "daemon config module-config blockchain --patch-json {\"a\":\"secret\"}":
    "daemon config module-config blockchain --patch-json …",
  "daemon config module-config blockchain --patch-json={\"a\":\"secret\"}":
    "daemon config module-config blockchain --patch-json=…",
  Deny & "--contract storage_module": Deny & "--contract storage_module",
}:
  want(said(text) == shown, "shown as " & said(text))
# A line at fault is shown and explained without what may be part of a value: `HUSH`.
const Setting = "daemon config module-config blockchain "
for (text, its) in {
  Setting & "--patch-json {\"store\": {\"key\": \"HUSH\"}}":
    (Setting & "--patch-json …", "belongs to no option"),
  Setting & "--set wallet.phrase=one two HUSH":
    (Setting & "--set wallet.phrase=…", "belongs to no option"),
  Setting & "--set wallet.phrase=one HUSH":
    (Setting & "--set wallet.phrase=…", "belongs to no option"),
  Setting & "--set wallet.phrase = HUSH":
    (Setting & "--set …", "--set takes KEY=VALUE"),
  Setting & "--set wallet.phrase=one --HUSH":
    (Setting & "--set wallet.phrase=…", "an option is unknown"),
  Setting & "--set --HUSH": (Setting & "--set …", "--set has no value"),
  Setting & "--set HUSH": (Setting & "--set …", "--set takes KEY=VALUE"),
  Setting & "--set =HUSH": (Setting & "--set …", "--set takes KEY=VALUE"),
  Setting & "--set": (Setting & "--set", "--set has no value"),
  Setting & "--json {\"key\":\"HUSH\"}":
    (Setting & "--json …", "--json has no place in this file"),
  Setting & "--json={\"key\":\"HUSH\"}":
    (Setting & "--json=…", "--json has no place in this file"),
  Setting & "-HUSH": (Setting & "…", "belongs to no option"),
  Setting & "@HUSH": (Setting & "…", "a file has no place"),
  Setting & "--patch-json {\"key\":HUSH}":
    (Setting & "--patch-json …", "--patch-json"),
  "daemon config module-config --set a=HUSH blockchain":
    ("daemon config module-config --set a=…", "say which instance"),
  "daemon config module-config wallet.phrase=HUSH":
    ("daemon config module-config …", "say which instance"),
  "daemon config module-confg blockchain --set a=HUSH":
    ("daemon config … --set a=…", "nothing else"),
  "HUSH two": ("…", "nothing else"),
  # What is no key before the first `=`.
  Setting & "--set {\"store\":{\"token\":\"HUSHabc==\"}}":
    (Setting & "--set …", "names with dots"),
  Setting & "--set={\"store\":{\"token\":\"HUSHabc==\"}}":
    (Setting & "--set=…", "names with dots"),
  Setting & "--set https://HUSH/?token=HUSH": (Setting & "--set …", "names with dots"),
  Setting & "--set=wallet.phrase=HUSH two":
    (Setting & "--set=wallet.phrase=…", "belongs to no option"),
  # A setting behind a rule, without its line break.
  Deny & "--contract storage_module " & Setting & "--set wallet.phrase=HUSH": (
    "policy add-rule --kind … --subject-instance … --action … --contract … --set wallet.phrase=…",
    "a line each",
  ),
  Deny & "--contract storage_module " & Setting & "HUSH": (
    "policy add-rule --kind … --subject-instance … --action … --contract …",
    "a line each",
  ),
  Deny & "--contract storage_module --patch-json={\"a\":\"HUSH\"}": (
    "policy add-rule --kind … --subject-instance … --action … --contract … --patch-json=…",
    "a line each",
  ),
  Deny & "--contract storage_module --set --HUSH": (
    "policy add-rule --kind … --subject-instance … --action … --contract … --set …",
    "a line each",
  ),
  # Words of a rule's line that no option takes.
  Deny & "--contract storage_module HUSH two":
    (Deny & "--contract storage_module …", "word 11 belongs to none"),
  Deny & "--HUSH=one --contract storage_module":
    (Deny & "… --contract storage_module", "word 9 is no option"),
  Deny & "-HUSH --contract storage_module":
    (Deny & "… --contract storage_module", "word 9 belongs to none"),
  "policy add-rule @HUSH": ("policy add-rule …", "word 3 belongs to none"),
  "policy add-rule --subject-any=HUSH --contract storage_module":
    ("policy add-rule --subject-any=… --contract storage_module", "takes no value"),
  Deny & "--contract --HUSH": (Deny & "--contract …", "--contract has no value"),
  Deny & "--contract": (Deny & "--contract", "--contract has no value"),
  Deny & "--contract storage_module --file HUSH":
    (Deny & "--contract storage_module --file …", "no place in this file"),
  Deny & "--contract storage_module --file=HUSH":
    (Deny & "--contract storage_module --file=…", "no place in this file"),
  "kept-rule HUSH": ("kept-rule …", "nothing else"),
}:
  let (shown, why) = its
  want(said(text) == shown, "shown as " & said(text) & ", not " & shown)
  let m = meaningOf(text, names)
  want(m.faults.anyIt(why in it), text & ": " & m.faults.join("; "))
  want(
    not m.faults.anyIt("HUSH" in it), text & " shows its value: " & m.faults.join("; ")
  )
# `logosctl` says these of a line that lcn-node finds nothing wrong with.
for (text, message, shown) in [
  (
    Setting & "--set a.b=123456789012345678901",
    "the number 123456789012345678901 is past 64 bits",
    "the number … is past 64 bits",
  ),
  (
    Setting & "--patch-json {\"a\":[{\"b\":\"HUSH\"}]}",
    "a.b is HUSH, not one of [\"a\", \"b\"]",
    "a.b is …, not one of [\"a\", \"b\"]",
  ),
  (Deny & "--contract storage_module", "no storage_module", "no storage_module"),
]:
  want(hushed(message, text) == shown, "said as " & hushed(message, text))
want(
  meaningOf(
    "daemon config module-config blockchain --set log.level=warn --patch-json " &
      "{\"a\":{\"b.c\":1}}",
    names,
  ).keys == @["log.level", "a.b.c"],
  "the keys of a setting",
)

# What was set on the running node, as a line ----------------------------------------------

let schema = dir / "settings.cddl"
writeFile(
  schema,
  """blockchain_config.root = {
  level: tstr,
  ? note: tstr,
  ? count: int64,
  ? on: bool,
  ? key: bstr,
  ? peers: [* tstr],
  ? deep: blockchain_config.deep,
  ? names: blockchain_config.names,
}
blockchain_config.names = { ? a: tstr, ? b: tstr, ? c: tstr }
blockchain_config.deep = {
  ? a: tstr,
  ? b: uint64,
  ? x: uint64,
  ? c: { ? d: tstr },
}
""",
)
let declaration = blockchainDeclaration(schema)

proc value(entries: varargs[(string, CborValue)]): seq[byte] =
  encodeCbor(cborMap(entries.mapIt((cbor(it[0]), it[1]))))

proc inner(entries: varargs[(string, CborValue)]): CborValue =
  cborMap(entries.mapIt((cbor(it[0]), it[1])))

proc settings(lines: varargs[string]): seq[Change] =
  for l in lines:
    for c in meaningOf(l, names).commands:
      result.add(changesOf(c))

proc withLine(on: seq[byte], line: string): seq[byte] =
  ## As a start runs it.
  let m = meaningOf(line, names)
  want(
    m.faults.len == 0 and m.commands.len == 1,
    "the line \"" & line & "\" is refused: " & m.faults.join("; "),
  )
  result = on
  for c in m.commands:
    result = settingApplied(declaration, Opt.some(result), c).valueOr:
      want(false, "the line \"" & line & "\" does not fit: " & error)
      return

proc live(
    base, value, next: seq[byte], before: seq[Change] = @[], now: seq[Change] = @[]
): Live =
  Live(
    name: "blockchain",
    declaration: declaration,
    value: value,
    base: Opt.some(base),
    next: next,
    before: before,
    now: now,
  )

const Set = "daemon config module-config blockchain "
let info = value(("level", cbor"info"), ("note", cbor"/old/path"))
let other = value(("level", cbor"info"), ("note", cbor"/new/path"))
let warned = value(("level", cbor"warn"), ("note", cbor"/old/path"))

block:
  # The build's own change goes on, and the person's stays.
  let c = carried(live(info, warned, other))
  want(c.fault.len == 0 and c.line == Set & "--set level=warn", "level: " & $c)
  want(
    withLine(other, c.line) == value(("level", cbor"warn"), ("note", cbor"/new/path")),
    "the person's key and the build's do not go together",
  )
  # Once the line is in the file there is nothing left to carry.
  let again =
    carried(live(info, warned, withLine(other, c.line), now = settings(c.line)))
  want(again.line.len == 0 and again.fault.len == 0, "carried twice: " & $again)

# Each form of a value, and back.
for (what, its) in {
  "a blank": value(("level", cbor"two words"), ("note", cbor"/old/path")),
  "quotes": value(("level", cbor("'a' \"b\" \\c")), ("note", cbor"/old/path")),
  "an end of line": value(("level", cbor("a\nb\t\x7f\xc2\x9b")), ("note", cbor"x")),
  "letters past ASCII": value(("level", cbor"Grüße €"), ("note", cbor"")),
  "texts that look like others": value(
    ("level", cbor"42"),
    ("note", cbor"true"),
    ("names", inner(("a", cbor"hex:00"), ("b", cbor"-1"), ("c", cbor"[1]"))),
  ),
  "numbers": value(("level", cbor"info"), ("count", cbor(-7'i64)), ("on", cbor(false))),
  "a large number":
    value(("level", cbor"info"), ("deep", inner(("b", cbor(high(uint64)))))),
  "bytes": value(("level", cbor"info"), ("key", cbor(@[0'u8, 255]))),
  "no bytes": value(("level", cbor"info"), ("key", cbor(newSeq[byte]()))),
  "a list": value(("level", cbor"info"), ("peers", cborArray(@[cbor"a b", cbor"c"]))),
  "an empty list":
    value(("level", cbor"info"), ("peers", cborArray(newSeq[CborValue]()))),
  "an empty map": value(("level", cbor"info"), ("deep", inner())),
  "a key that is gone": value(("level", cbor"info")),
}:
  let c = carried(live(info, its, other))
  want(c.fault.len == 0 and c.line.len > 0, what & ": " & $c)
  if c.line.len == 0:
    continue
  want(c.line.isWord == false and c.line.controlLine == 0, what & ": " & c.line)
  want(withLine(info, c.line) == its, what & " is not what was set: " & c.line)
  want(
    said(c.line).find("words") < 0 and said(c.line).find("hex:") < 0,
    what & " is shown: " & said(c.line),
  )

block:
  # In a map: two keys that are gone and one that is new, and the key beside them is
  # the build's.
  let base = value(
    ("level", cbor"info"),
    ("deep", inner(("a", cbor"1"), ("b", cbor(1'u64)), ("x", cbor(1'u64)))),
  )
  let its = value(
    ("level", cbor"info"),
    ("deep", inner(("b", cbor(1'u64)), ("c", inner(("d", cbor"new"))))),
  )
  let next = value(
    ("level", cbor"info"),
    ("deep", inner(("a", cbor"1"), ("b", cbor(2'u64)), ("x", cbor(1'u64)))),
  )
  let c = carried(live(base, its, next))
  want(c.fault.len == 0, "keys that are gone: " & $c)
  want(
    withLine(next, c.line) ==
      value(
        ("level", cbor"info"),
        ("deep", inner(("b", cbor(2'u64)), ("c", inner(("d", cbor"new"))))),
      ),
    "keys that are gone: " & c.line,
  )
  want(c.keys.shown == "deep.a, deep.c, deep.x", "the keys: " & c.keys.shown)
  want(
    said(c.line) ==
      "daemon config module-config blockchain --unset deep.a --unset deep.x --set deep.c=…",
    "shown: " & said(c.line),
  )

want(
  @[@["log", "level"], @["a b"], @["\x1b[2J", "x.y"]].shown ==
    "log.level, \"a\\u0020b\", \"\\u001b[2J\".\"x.y\"",
  "keys are shown as " & @[@["log", "level"], @["a b"], @["\x1b[2J", "x.y"]].shown,
)

block:
  # Both changed one key.
  let debug = settings(Set & "--set level=debug")
  let trace = settings(Set & "--set level=trace")
  let base = value(("level", cbor"debug"))
  let its = value(("level", cbor"warn"))
  let same = carried(live(base, its, base, before = debug, now = debug))
  want(same.line == Set & "--set level=warn", "the node's change is newer: " & $same)
  let newer =
    carried(live(base, its, value(("level", cbor"trace")), before = debug, now = trace))
  want(
    newer.line.len == 0 and newer.older == @[@["level"]] and newer.fault.len == 0,
    "the file's line is newer: " & $newer,
  )
  let gone = carried(live(base, its, value(("level", cbor"info")), before = debug))
  want(
    gone.line.len == 0 and gone.older == @[@["level"]],
    "the line was taken out of the file since: " & $gone,
  )
  let whole = settings(Set & "--patch-json {\"deep\":{\"a\":\"1\"}}")
  let below = value(("level", cbor"info"), ("deep", inner(("a", cbor"2"))))
  let above = carried(live(value(("level", cbor"info")), below, base, now = whole))
  want(above.older == @[@["deep"]], "a line for a key below: " & $above)

block:
  # The module is given what it was given before, so nothing on the node changes. Only a
  # line that is new since then can be taken for the later word.
  let same = settings(Set & "--set level=info")
  want(unheard(live(info, warned, info)).len == 0, "no line, and one is named")
  want(
    unheard(live(info, warned, info, before = same, now = same)).len == 0,
    "a line that was there already is named",
  )
  want(
    unheard(live(info, warned, info, now = same)) == @[@["level"]],
    "a new line without effect is not named",
  )
  want(
    unheard(live(info, warned, info, before = same)) == @[@["level"]],
    "a line that is gone, without effect, is not named",
  )
  want(
    unheard(live(info, warned, info, now = settings(Set & "--set note=/old/path"))).len ==
      0,
    "a line for another key is named",
  )

block:
  # The person set a map where the build gave none, and now the build gives one too: the
  # person's keys stand beside the build's.
  let its =
    value(("level", cbor"info"), ("deep", inner(("c", inner(("d", cbor"mine"))))))
  let next = value(("level", cbor"info"), ("deep", inner(("a", cbor"build"))))
  let c = carried(live(value(("level", cbor"info")), its, next))
  want(c.fault.len == 0 and c.keys == @[@["deep"]], "a map of both: " & $c)
  want(
    withLine(next, c.line) ==
      value(
        ("level", cbor"info"),
        ("deep", inner(("a", cbor"build"), ("c", inner(("d", cbor"mine"))))),
      ),
    "a map of both: " & c.line,
  )

block:
  # What the configuration gave before is not known.
  var x = live(info, warned, other)
  x.base = Opt.none(seq[byte])
  let c = carried(x)
  want(
    c.line.len == 0 and "level, note" in c.fault and "warn" notin c.fault and
      "own-changes: " & Set & "--set KEY=VALUE" in c.fault,
    "an unknown base: " & $c,
  )
  x.now = settings(Set & "--set level=error --set note=mine")
  let decided = carried(x)
  want(
    decided.fault.len == 0 and decided.older == @[@["level"], @["note"]],
    "the file decides: " & $decided,
  )

block:
  # What no line can say. The message says to write a line for the key, and that helps.
  let its = value(
    ("level", cbor"info"),
    ("names", cborMap((cbor(1'u64), cbor"x"))),
    ("note", cbor"/old/path"),
  )
  let c = carried(live(info, its, other))
  want(
    c.line.len == 0 and "no form as a line: names" in c.fault and
      "own-changes: " & Set & "--set KEY=VALUE, or --patch-json" in c.fault,
    "a key that is no text: " & $c,
  )
  let line = Set & "--patch-json {\"names\":{\"a\":\"x\"}}"
  let decided = carried(live(info, its, withLine(other, line), now = settings(line)))
  want(
    decided.fault.len == 0 and decided.line.len == 0 and decided.older == @[@["names"]],
    "a line for a key that is no text: " & $decided,
  )

refused(Set & "--unset a=b", "--unset takes a key")
refused(Set & "--unset [\"a\"]", "--unset takes a key")
refused(Set & "--json {}", "has no place in this file")
want(
  meaningOf(Set & "--unset log.level", names).keys == @["log.level"],
  "--unset's key is not among the keys",
)
want(
  said(Set & "--unset log.level --unset=note") == Set & "--unset log.level --unset=note",
  "--unset is shown as " & said(Set & "--unset log.level --unset=note"),
)

# The file ---------------------------------------------------------------------------------

let config = dir / "config"
createDir(config)
discard chmod(cstring(config), Mode(0o700))
let file = config / OwnChangesName
want(readOwn(file).get.isNone, "a missing file is not none")
want(
  writeOwn(file, "one\n").isOk and readOwn(file).get.get == "one\n", "write and read"
)
var st: Stat
want(stat(cstring(file), st) == 0 and (st.st_mode.int and 0o7777) == 0o600, "not 0600")
template refusedFile(why: string) =
  let r = readOwn(file)
  want(r.isErr and why in r.error, "should say \"" & why & "\", says " & $r)

for mode in [0o644, 0o640, 0o602, 0o400, 0o700]:
  discard chmod(cstring(file), Mode(mode))
  refusedFile("chmod 600")
discard chmod(cstring(file), Mode(0o600))
discard chmod(cstring(config), Mode(0o777))
refusedFile("can be changed by others")
discard chmod(cstring(config), Mode(0o700))
writeFile(file, "a\nb \x1b[2J\n")
refusedFile("line 2 holds a control character")
removeFile(file)
writeFile(config / "else", "one\n")
createSymlink(config / "else", file)
refusedFile("symbolic link")
removeFile(file)
createDir(file)
refusedFile("not a regular file")
removeDir(file)
want(mkfifo(cstring(file), Mode(0o600)) == 0, "mkfifo")
refusedFile("not a regular file")

removeDir(dir)
if failed > 0:
  die($failed & " of " & $checks & " checks failed")
echo "own_changes_check: ", checks, " checks passed (", back, " rules written as lines)"
