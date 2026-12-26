## lcn-node's side of `<data-dir>/config/own-changes` [IMPL-DECISION G1426]: the
## table of its instances and contracts that `ownrules.nim` reads the lines with, and
## the texts that are its own.
##
## lcn-node sets its own configuration at each start and upgrade and has `logosctl` run
## the lines on it: `lcn_node.nim` runs the commands.

import std/[algorithm, json, os, sequtils, strutils]
import results
import logos_daemon/[config, ctlhelpers]
import ./[nodelib, ownrules]
export ownrules

const
  TakenMark* = "# taken over by lcn-node"

  NewOwnChanges* = """# lcn-node: your own rules and settings for this node.
#
# lcn-node sets its own configuration at each start and each upgrade. Then it has logosctl run the lines of
# this file on it. One command for each line. Words are split at blanks, and quotes are not read:
#
#   policy add-rule --kind deny --subject-instance lcn_call --action call --contract storage_module --method upload_file --provider storage
#   daemon config module-config blockchain --set log.level=warn
#
# Write the names that you see. "storage" is the present instance, also after an upgrade has made it storage_g2.
# "storage_module" is the contract that this build has.
#
#   a value with a blank:      --set some.key="two\u0020words"
#   several keys at once:      --patch-json {"some":{"key":1,"list":["a","b"]}}
#   a key to remove:           --unset some.key
#
# "lcn-node changes" checks the file, also while the node runs. A line that names something this build does not
# have stops the start. Put # before it to start without it.
#
# lcn-node adds lines at the end: what was set on the running node with "lcn-node ctl", a deny rule or a value of a
# module, when the next start or upgrade would take it away. A later line holds. It changes no line of yours.
"""

proc ownLines*(text: string): seq[OwnLine] =
  ownLines(text, TakenMark)

proc namedInstances*(n: InstanceNames): seq[NamedInstance] =
  for (base, module, present) in [
    (StorageInstance, StorageModule, n.storage),
    (LezRlnInstance, LezRlnModule, n.lezRln),
    (RlnInstance, RlnModule, n.rln),
    (MembershipAllocInstance, MembershipAllocModule, n.membershipAlloc),
    (DeliveryInstance, DeliveryModule, n.delivery),
    (BlockchainInstance, BlockchainModule, n.blockchain),
    (OpenmetricsInstance, OpenmetricsModule, n.openmetrics),
  ]:
    result.add(NamedInstance(base: base, module: module, present: present))

proc blockchainVersions(share: string): Result[seq[(string, string)], string] =
  ## The versions of `policy-classes.json` with their files, the newest first.
  var found: seq[(int, string, string)]
  try:
    for version, file in parseFile(share / "policy-classes.json")["contracts"]:
      found.add((parseInt(version[1 .. ^1]), version, share / file.getStr))
  except CatchableError as e:
    return err(share / "policy-classes.json" & ": " & e.msg)
  found.sort(order = SortOrder.Descending)
  ok(found.mapIt((it[1], it[2])))

proc moduleContracts*(p: NodePaths, whole = true): Result[seq[ModuleContract], string] =
  ## Every contract of the seven modules' packages. `whole` false: one that cannot be
  ## read is left out, for packages of another build.
  var found: seq[ModuleContract]
  proc add(
      name, version, path: string, interfaces: seq[string], described = ""
  ): Result[void, string] =
    let names = resolveContractSpec("@" & path, interfaces).valueOr:
      return
        if whole:
          err(error)
        else:
          ok()
    var args = @["--contract=@" & path]
    for i in interfaces:
      args.add("--interface=" & i)
    found.add(
      ModuleContract(
        name: name, version: version, args: args, described: described, names: names
      )
    )
    ok()

  let (fetch, metrics) = (p.storageFetchCddl, p.metricsSourceCddl)
  ?add(StorageModule, "", p.storagePackage / "storage_module.cddl", @[fetch, metrics])
  ?add(LezRlnModule, "", p.lezRlnPackage / "lez_rln_module.cddl", @[])
  ?add(RlnModule, "", p.rlnPackage / "rln_module.cddl", @[])
  ?add(
    MembershipAllocModule,
    "",
    p.membershipAllocPackage / "membership_allocation_client_module.cddl",
    @[],
  )
  ?add(DeliveryModule, "", p.deliveryPackage / "delivery_module.cddl", @[metrics])
  let share = p.blockchainPackage / "share" / "logos-blockchain-module"
  let versions = blockchainVersions(share)
  if versions.isErr and whole:
    return err(versions.error)
  for i, (version, path) in versions.get(@[]):
    let its =
      if "_implements" in readFile(path):
        @[metrics]
      else:
        @[]
    ?add(
      BlockchainModule,
      version,
      path,
      its,
      if i == 0:
        share / "blockchain_module.lcnbd"
      else:
        "",
    )
  ?add(OpenmetricsModule, "", p.openmetricsPackage / "openmetrics_module.cddl", @[])
  ?add("lcn.storage_fetch", "", fetch, @[])
  ?add("lcn.metrics_source", "", metrics, @[])
  ok(found)

proc nodeNames*(n: InstanceNames, contracts: seq[ModuleContract]): NodeNames =
  NodeNames(by: "lcn-node", instances: namedInstances(n), contracts: contracts)

# A deny that can hide from lcn-node that the node is ready ---------------------------------

func control*(m: Meaning): bool =
  ## What lcn-node asks the Runtime as `logosctl`.
  let a = m.asked
  m.kind == "deny" and a.scope == "runtime-control" and not a.remote and not a.events and
    a.has(config.CtlInstance, CtlModule) and
    (a.methods.len == 0 or "list_modules" in a.methods or "get_readiness" in a.methods)

func deliveryState*(m: Meaning): bool =
  ## What it asks delivery through `lcn_call`.
  let a = m.asked
  m.kind == "deny" and a.contract == DeliveryModule and
    a.has(config.CliInstance, CliModule) and
    (a.methods.len == 0 or a.methods.anyIt(it.endsWith("node_state"))) and
    a.actions.anyIt(it in ["call", "establish-route"])
