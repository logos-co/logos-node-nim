## spike-config: writes the M2.2 + C1 spike's logos-core-nim.app-config.v1 (mobile plan §5
## steps 1-5; C1 stage 2): the library's built-in reference orchestrator (`lcn_orchestrator`,
## `builtin_orchestrator: true`, G954) as the orchestration instance `orch`, with `"disabled"`
## restart overrides for `storage`, `delivery` and `rln` (G956); and `spike_module`,
## `storage_module`, `delivery_module`, `rln_module` and `openmetrics_module`, each
## `direct_static` under its module name as the binding (the tables `lcn-common static-table`
## writes), with their packages' contracts, configuration declarations and provisioned values
## as lcn-node gives them (src/nodelib.nim), except:
##
## - delivery: lcn-node's standalone value (no RLN, no discovery), with the peer's QUIC
##   address as its one static node;
## - rln: no registry and `provision: false`, so no route to lez_rln_module is needed;
## - openmetrics: storage and delivery as its targets, on a free loopback port;
## - storage: the peer's storage node (its DHT SPR) as its one `network.bootstrap` node, so
##   the manifest lookup, which asks the DHT only, can find the peer.
##
## Policy allow-all [IMPL]: the spike is about sharing a process; the Capability Authority is
## not exercised. Every instance gets lcn-node's initial permissions (host-ambient, G110).
##
##   spike-config OUT BASE PEER_MULTIADDR STORAGE_PKG DELIVERY_PKG RLN_PKG OPENMETRICS_PKG
##                FETCH_CDDL METRICS_CDDL STORAGE_BOOTSTRAP_SPR
##
## Prints the openmetrics port.

import std/[algorithm, nativesockets, net, os]
import results
import logos_sdk_common/cbor
import logos_sdk_common/iface/accept
import logos_core/orchestration
import logos_core/runtime/host_config_types
from logos_core/permissions import HostAmbient, HostAmbientConstraints

proc die(msg: string) {.noreturn.} =
  stderr.writeLine("spike-config: " & msg)
  quit(1)

proc readBytes(path: string): seq[byte] =
  if not fileExists(path):
    die(path & " does not exist")
  let s = readFile(path)
  @(s.toOpenArrayByte(0, s.high))

proc rootOf(path: string, interfaces: openArray[string] = []): seq[byte] =
  let set = acceptContractSet(readFile(path), interfaces).valueOr:
    die(path & ": " & error)
  @(set.primary.root)

proc commitment(root: seq[byte]): SchemaCommitment =
  SchemaCommitment(schema_root: root)

proc cmpBytes(x, y: seq[byte]): int =
  for i in 0 ..< min(x.len, y.len):
    if x[i] != y[i]:
      return cmp(int(x[i]), int(y[i]))
  cmp(x.len, y.len)

proc ascending(roots: varargs[seq[byte]]): seq[SchemaCommitment] =
  var r = @roots
  r.sort(cmpBytes)
  for x in r:
    result.add commitment(x)

proc freePort(): uint16 =
  let s = newSocket(Domain.AF_INET, SockType.SOCK_STREAM, Protocol.IPPROTO_TCP)
  s.bindAddr(Port(0), "127.0.0.1")
  result = uint16(s.getLocalAddr()[1])
  s.close()

proc staticImpl(binding: string): LcnAppImplementation =
  LcnAppImplementation(
    kind: LcnAppImplementationKind.Direct_static,
    arm_Direct_static: LcnAppImplementationARDirectStaticMap(binding: binding),
  )

proc storageValue(bootstrap: string): seq[byte] =
  encodeCbor(
    cborMap(
      (
        cbor"network",
        cborMap(
          (cbor"listen_ip", cbor"127.0.0.1"),
          (cbor"nat", cborMap((cbor"extip", cbor"127.0.0.1"))),
          (cbor"bootstrap", cborArray(cbor(bootstrap))),
        ),
      ),
      (cbor"log", cborMap((cbor"level", cbor"info"))),
    )
  )

proc deliveryValue(peer: string): seq[byte] =
  encodeCbor(
    cborMap(
      (cbor"listen_ip", cbor"127.0.0.1"),
      (cbor"tcp_port", cbor(0'u64)),
      (cbor"quic", cbor(true)),
      (cbor"discv5", cbor(false)),
      (cbor"discovery", cbor"none"),
      (cbor"mix", cbor(false)),
      (cbor"static_nodes", cborArray(cbor(peer))),
      (cbor"dns_name_servers", cborArray(cbor"127.0.0.1")),
      (cbor"log_level", cbor"info"),
    )
  )

proc rlnValue(): seq[byte] =
  encodeCbor(
    cborMap(
      (cbor"epoch_size_sec", cbor(10'u64)),
      (cbor"provision", cbor(false)),
      (cbor"log", cborMap((cbor"level", cbor"info"))),
    )
  )

proc openmetricsValue(port: uint16): seq[byte] =
  encodeCbor(
    cborMap(
      (cbor"listen_host", cbor"127.0.0.1"),
      (cbor"port", cbor(uint64(port))),
      (cbor"auto_start", cbor(true)),
      (cbor"scrape_timeout_ms", cbor(5000'u64)),
      (
        cbor"targets",
        cborArray(
          cborMap(
            (cbor"name", cbor"storage_module"),
            (cbor"label", cbor"storage"),
            (cbor"format", cbor"data"),
          ),
          cborMap(
            (cbor"name", cbor"delivery_module"),
            (cbor"label", cbor"delivery"),
            (cbor"format", cbor"text"),
          ),
        ),
      ),
    )
  )

proc main() =
  let a = commandLineParams()
  if a.len != 10:
    die(
      "OUT BASE PEER STORAGE DELIVERY RLN OPENMETRICS FETCH_CDDL METRICS_CDDL " &
        "STORAGE_BOOTSTRAP_SPR"
    )
  let (outPath, base, peer) = (a[0], a[1], a[2])
  let (storagePkg, deliveryPkg, rlnPkg, omPkg) = (a[3], a[4], a[5], a[6])
  let (fetchCddl, metricsCddl, storageBootstrap) = (a[7], a[8], a[9])
  let fetchDoc = readFile(fetchCddl)
  let metricsDoc = readFile(metricsCddl)
  let port = freePort()
  proc entry(
      instance, module, pkg: string,
      primary: seq[byte],
      implements: seq[SchemaCommitment],
      value: seq[byte],
  ): LcnAppModule =
    LcnAppModule(
      instance: instance,
      module: module,
      implementation: staticImpl(module),
      primary_contract: Opt.some(commitment(primary)),
      implements:
        (if implements.len > 0: Opt.some(implements) else: Opt.none(seq[SchemaCommitment])),
      configuration: Opt.some(readBytes(pkg / "configuration-declaration.cbor")),
      provisioned_configuration: Opt.some(value),
      state_assignment: Opt.some(instance),
    )
  let disabled = LcnOrchestratorRestart(
    kind: LcnOrchestratorRestartKind.Disabled,
    arm_Disabled: LcnOrchestratorRestartARDisabledMap(),
  )
  let orchSettings = OrchestratorSettings(
    defaults: Opt.some(@[
      LcnOrchestratorDefault(module: "spike_module", instance: "spike"),
      LcnOrchestratorDefault(module: "storage_module", instance: "storage"),
      LcnOrchestratorDefault(module: "delivery_module", instance: "delivery"),
      LcnOrchestratorDefault(module: "rln_module", instance: "rln"),
      LcnOrchestratorDefault(module: "openmetrics_module", instance: "openmetrics"),
    ]),
    overrides: Opt.some(@[
      LcnOrchestratorOverride(instance: "storage", restart: disabled),
      LcnOrchestratorOverride(instance: "delivery", restart: disabled),
      LcnOrchestratorOverride(instance: "rln", restart: disabled),
    ]),
  )
  let orchDecl = orchestratorDeclaration().valueOr:
    die("orchestratorDeclaration: " & error)
  let orchValue = encodeSettings(orchSettings).valueOr:
    die("encodeSettings: " & error)
  let modules = @[
    LcnAppModule(
      instance: "orch",
      module: OrchestratorModule,
      implementation: staticImpl(OrchestratorBinding),
      configuration: Opt.some(orchDecl),
      provisioned_configuration: Opt.some(orchValue),
      state_assignment: Opt.some("orch"),
    ),
    LcnAppModule(
      instance: "spike",
      module: "spike_module",
      implementation: staticImpl("spike_module"),
      state_assignment: Opt.some("spike"),
    ),
    entry(
      "storage", "storage_module", storagePkg,
      rootOf(storagePkg / "storage_module.cddl", [fetchDoc, metricsDoc]),
      ascending(rootOf(fetchCddl), rootOf(metricsCddl)),
      storageValue(storageBootstrap),
    ),
    entry(
      "delivery", "delivery_module", deliveryPkg,
      rootOf(deliveryPkg / "delivery_module.cddl", [metricsDoc]),
      ascending(rootOf(metricsCddl)),
      deliveryValue(peer),
    ),
    entry(
      "rln", "rln_module", rlnPkg,
      rootOf(rlnPkg / "rln_module.cddl"), @[], rlnValue(),
    ),
    entry(
      "openmetrics", "openmetrics_module", omPkg,
      rootOf(omPkg / "openmetrics_module.cddl"), @[], openmetricsValue(port),
    ),
  ]
  let ambient =
    @[LcnAppPermissionSetting(permission: HostAmbient, constraints: HostAmbientConstraints)]
  var initial: seq[LcnAppInitialSettings]
  for m in modules:
    initial.add LcnAppInitialSettings(module: m.module, permissions: ambient)
  initial.sort(
    proc(x, y: LcnAppInitialSettings): int =
      cmpBytes(encodeCbor(toCbor(x)), encodeCbor(toCbor(y)))
  )
  let cfg = LcnAppConfig(
    runtime: LcnAppRuntime(
      work_dir: base / "work",
      store_dir: Opt.some(base / "store"),
      state_root: Opt.some(base / "state"),
    ),
    policy: LcnAppPolicy(
      kind: LcnAppPolicyKind.Allow_all, arm_Allow_all: LcnAppPolicyARAllowAllMap()
    ),
    orchestration: "orch",
    builtin_orchestrator: Opt.some(true),
    modules: modules,
    permissions: Opt.some(LcnAppPermissions(initial: Opt.some(initial))),
  )
  let bytes = encodeCbor(toCbor(cfg))
  var text = newString(bytes.len)
  for i, b in bytes:
    text[i] = char(b)
  writeFile(outPath, text)
  echo port

main()
