## demo_config.nim: shared logos-core-nim.app-config.v1 generator for BOTH the Android and
## iOS M2.7 demo apps (mobile plan §4 M2.7, §5; DECISIONS G954-G956).
##
## Built against the same logos-core-nim revision as liblogos_runtime / LogosRuntime.framework.
##
## Produces a real Capability Authority policy (`ca` instance of `logos_capability_authority`,
## NOT allow-all), `builtin_orchestrator: true` (`orch` on `lcn_orchestrator` with `"disabled"`
## restart overrides for `storage`, `delivery` and `rln`, G956), and all five `direct_static`
## module instances (`demo`, `storage`, `delivery`, `rln`, `openmetrics`).
##
## Usage:
##   demo-config --out PATH --base DIR --delivery-peer MULTIADDR --storage-bootstrap SPR \
##     --storage-pkg DIR --delivery-pkg DIR --rln-pkg DIR --openmetrics-pkg DIR \
##     --fetch-cddl PATH --metrics-cddl PATH \
##     [--listen-ip IP] [--storage-extip IP] [--openmetrics-port PORT] \
##     [--android-transport] [--endpoint-dir DIR]

import std/[algorithm, os, strutils]
import results
import logos_sdk_common/cbor
import logos_sdk_common/iface/accept
import logos_core/orchestration
import logos_core/runtime/host_config_types

proc die(msg: string) {.noreturn.} =
  stderr.writeLine("demo-config: " & msg)
  quit(1)

proc readBytes(path: string): seq[byte] =
  if not fileExists(path):
    die(path & " does not exist")
  let s = readFile(path)
  @(s.toOpenArrayByte(0, s.high))

proc rootOf(path: string, interfaces: openArray[string] = []): seq[byte] =
  if not fileExists(path):
    die(path & " does not exist")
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

proc cset[T](xs: openArray[T]): seq[T] =
  ## Ascending by deterministic-CBOR bytes (AUTHORITY-POLICY.md).
  result = @xs
  result.sort(
    proc(x, y: T): int =
      cmpBytes(encodeCbor(toCbor(x)), encodeCbor(toCbor(y)))
  )

proc csetStrings(xs: openArray[string]): seq[string] =
  result = @xs
  result.sort(
    proc(x, y: string): int =
      cmpBytes(encodeCbor(cbor(x)), encodeCbor(cbor(y)))
  )

proc ascending(roots: varargs[seq[byte]]): seq[SchemaCommitment] =
  var r = @roots
  r.sort(cmpBytes)
  for x in r:
    result.add commitment(x)

proc staticImpl(binding: string): LcnAppImplementation =
  LcnAppImplementation(
    kind: LcnAppImplementationKind.Direct_static,
    arm_Direct_static: LcnAppImplementationARDirectStaticMap(binding: binding),
  )

proc declName(name: string): LcnApDecl =
  LcnApDecl(kind: LcnApDeclKind.Tstr, arm_Tstr: name)

proc exactContract(root: seq[byte]): LcnApProviderAccessContractChoice =
  LcnApProviderAccessContractChoice(
    kind: LcnApProviderAccessContractChoiceKind.logos_Schema_commitment,
    arm_logos_Schema_commitment: commitment(root),
  )

proc paScope(
    contract: LcnApProviderAccessContractChoice,
    actions: openArray[LcnApActionKind],
    providers = Opt.none(LcnApSelector),
    access = Opt.none(LcnApAccess),
): LcnApScope =
  var acts: seq[LcnApAction]
  for a in actions:
    acts.add LcnApAction(kind: a)
  LcnApScope(
    kind: LcnApScopeKind.lcn_Ap_provider_access,
    arm_lcn_Ap_provider_access: LcnApProviderAccess(
      contract: contract,
      actions: cset(acts),
      providers: providers,
      access: access,
    ),
  )

proc rcScope(
    methods = Opt.none(seq[LcnApDecl]),
    events = Opt.none(seq[LcnApDecl]),
    targets = Opt.none(LcnApSelector),
): LcnApScope =
  LcnApScope(
    kind: LcnApScopeKind.lcn_Ap_runtime_control,
    arm_lcn_Ap_runtime_control: LcnApRuntimeControl(
      methods: methods,
      events: events,
      targets: targets,
    ),
  )

proc meScope(
    targets: LcnApSelector,
    actions: openArray[LcnApModuleExecutionActionsLIChoiceKind],
    modes: openArray[LcnApModuleExecutionModesLIChoiceKind],
): LcnApScope =
  var acts: seq[LcnApModuleExecutionActionsLIChoice]
  for a in actions:
    acts.add LcnApModuleExecutionActionsLIChoice(kind: a)
  var ms: seq[LcnApModuleExecutionModesLIChoice]
  for m in modes:
    ms.add LcnApModuleExecutionModesLIChoice(kind: m)
  LcnApScope(
    kind: LcnApScopeKind.lcn_Ap_module_execution,
    arm_lcn_Ap_module_execution: LcnApModuleExecution(
      targets: targets,
      actions: cset(acts),
      modes: Opt.some(cset(ms)),
    ),
  )

proc allowRule(subject: LcnApSubject, scopes: openArray[LcnApScope]): LcnApRule =
  LcnApRule(
    kind: LcnApRuleKind.lcn_Ap_allow,
    arm_lcn_Ap_allow: LcnApAllow(subject: subject, scopes: cset(scopes)),
  )

proc storageValue(listenIp, extIp, bootstrap, storeKind: string): seq[byte] =
  var netEntries = @[
    (cbor"listen_ip", cbor(listenIp)),
    (cbor"listen_port", cbor(0'u64)),
  ]
  if extIp.len > 0:
    netEntries.add (cbor"nat", cborMap((cbor"extip", cbor(extIp))))
  if bootstrap.len > 0:
    netEntries.add (cbor"bootstrap", cborArray(cbor(bootstrap)))
  var entries = @[
    (cbor"network", cborMap(netEntries)),
    (cbor"log", cborMap((cbor"level", cbor"info"))),
  ]
  if storeKind.len > 0:
    entries.add (cbor"store", cborMap((cbor"kind", cbor(storeKind))))
  encodeCbor(cborMap(entries))

proc deliveryValue(listenIp, peer: string): seq[byte] =
  var entries = @[
    (cbor"listen_ip", cbor(listenIp)),
    (cbor"tcp_port", cbor(0'u64)),
    (cbor"quic", cbor(true)),
    (cbor"discv5", cbor(false)),
    (cbor"discovery", cbor"none"),
    (cbor"mix", cbor(false)),
    (cbor"dns_name_servers", cborArray(cbor"127.0.0.1")),
    (cbor"log_level", cbor"info"),
  ]
  if peer.len > 0:
    entries.add (cbor"static_nodes", cborArray(cbor(peer)))
  encodeCbor(cborMap(entries))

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

proc authorityPolicy(
    orchSettings: OrchestratorSettings,
    storagePrimary, deliveryPrimary, rlnPrimary, omPrimary, metricsSource: seq[byte],
): LcnAuthorityPolicy =
  let needs = orchestratorNeeds(orchSettings).valueOr:
    die("orchestratorNeeds: " & error)
  var orchMethods: seq[LcnApDecl]
  var seenMethods: seq[string]
  for m in needs.everyInstance:
    if m notin seenMethods:
      seenMethods.add m
      orchMethods.add declName(m)
  var starts: seq[string]
  for o in needs.origins:
    if o.methodName notin seenMethods:
      seenMethods.add o.methodName
      orchMethods.add declName(o.methodName)
    if o.methodName == "start_module" and o.instance notin starts:
      starts.add o.instance

  type A = LcnApActionKind
  let rcRouteMethods =
    cset([declName("close_route"), declName("establish_route"), declName("renew_route")])
  let routeWithEvents = [A.Call, A.Establish_route, A.Renew_route, A.Subscribe_event]
  let routeNoEvents = [A.Call, A.Establish_route, A.Renew_route]

  let rules = @[
    # Capability Authority's own observed_change notifications.
    allowRule(
      LcnApSubject(modules: Opt.some(@["logos_capability_authority"])),
      [
        paScope(
          LcnApProviderAccessContractChoice(
            kind: LcnApProviderAccessContractChoiceKind.Capability_authority
          ),
          [A.Publish_event],
          access = Opt.some(LcnApAccess(publish_events: Opt.some(@[declName("observed_change")]))),
        )
      ],
    ),
    # Built-in orchestrator grants from orchestratorNeeds(orchSettings).
    allowRule(
      LcnApSubject(instances: Opt.some(@["orch"])),
      [
        rcScope(methods = Opt.some(cset(orchMethods))),
        meScope(
          LcnApSelector(instances: Opt.some(csetStrings(starts))),
          [LcnApModuleExecutionActionsLIChoiceKind.Start],
          [LcnApModuleExecutionModesLIChoiceKind.Direct],
        ),
      ],
    ),
    # demo_module: readiness observation and routes to the four modules (no start_module).
    allowRule(
      LcnApSubject(instances: Opt.some(@["demo"])),
      [
        rcScope(
          methods = Opt.some(@[declName("get_readiness")]),
          targets = Opt.some(
            LcnApSelector(
              modules: Opt.some(
                csetStrings(
                  ["storage_module", "delivery_module", "rln_module", "openmetrics_module"]
                )
              )
            )
          ),
        ),
        rcScope(methods = Opt.some(rcRouteMethods)),
        paScope(exactContract(storagePrimary), [A.Discover]),
        paScope(
          exactContract(storagePrimary),
          routeWithEvents,
          providers = Opt.some(LcnApSelector(instances: Opt.some(@["storage"]))),
        ),
        paScope(exactContract(deliveryPrimary), [A.Discover]),
        paScope(
          exactContract(deliveryPrimary),
          routeWithEvents,
          providers = Opt.some(LcnApSelector(instances: Opt.some(@["delivery"]))),
        ),
        paScope(exactContract(rlnPrimary), [A.Discover]),
        paScope(
          exactContract(rlnPrimary),
          routeWithEvents,
          providers = Opt.some(LcnApSelector(instances: Opt.some(@["rln"]))),
        ),
        paScope(exactContract(omPrimary), [A.Discover]),
        paScope(
          exactContract(omPrimary),
          routeNoEvents,
          providers = Opt.some(LcnApSelector(instances: Opt.some(@["openmetrics"]))),
        ),
      ],
    ),
    # openmetrics_module: least-privilege lcn.metrics_source only to storage and delivery.
    allowRule(
      LcnApSubject(instances: Opt.some(@["openmetrics"])),
      [
        rcScope(methods = Opt.some(rcRouteMethods)),
        paScope(exactContract(metricsSource), [A.Discover]),
        paScope(
          exactContract(metricsSource),
          routeNoEvents,
          providers = Opt.some(LcnApSelector(instances: Opt.some(csetStrings(["storage", "delivery"])))),
        ),
      ],
    ),
    # Modules that emit events on their primary contract.
    allowRule(
      LcnApSubject(instances: Opt.some(@["storage"])),
      [paScope(exactContract(storagePrimary), [A.Publish_event])],
    ),
    allowRule(
      LcnApSubject(instances: Opt.some(@["delivery"])),
      [paScope(exactContract(deliveryPrimary), [A.Publish_event])],
    ),
    allowRule(
      LcnApSubject(instances: Opt.some(@["rln"])),
      [paScope(exactContract(rlnPrimary), [A.Publish_event])],
    ),
  ]
  LcnAuthorityPolicy(source: "m27-demo.mobile", rules: cset(rules))

proc main() =
  let a = commandLineParams()
  var
    outPath = ""
    base = ""
    deliveryPeer = ""
    storageBootstrap = ""
    storagePkg = ""
    deliveryPkg = ""
    rlnPkg = ""
    omPkg = ""
    fetchCddl = ""
    metricsCddl = ""
    listenIp = "127.0.0.1"
    storageExtIp = ""
    storageStoreKind = ""
    omPort = 0'u16
    androidTransport = false
    endpointDir = Opt.none(string)

  proc needVal(idx: var int, flag: string): string =
    inc idx
    if idx >= a.len:
      die(flag & " requires a value")
    a[idx]

  var i = 0
  while i < a.len:
    case a[i]
    of "--out": outPath = needVal(i, "--out")
    of "--base": base = needVal(i, "--base")
    of "--delivery-peer": deliveryPeer = needVal(i, "--delivery-peer")
    of "--storage-bootstrap": storageBootstrap = needVal(i, "--storage-bootstrap")
    of "--storage-pkg": storagePkg = needVal(i, "--storage-pkg")
    of "--delivery-pkg": deliveryPkg = needVal(i, "--delivery-pkg")
    of "--rln-pkg": rlnPkg = needVal(i, "--rln-pkg")
    of "--openmetrics-pkg": omPkg = needVal(i, "--openmetrics-pkg")
    of "--fetch-cddl": fetchCddl = needVal(i, "--fetch-cddl")
    of "--metrics-cddl": metricsCddl = needVal(i, "--metrics-cddl")
    of "--listen-ip": listenIp = needVal(i, "--listen-ip")
    of "--storage-extip": storageExtIp = needVal(i, "--storage-extip")
    of "--storage-store-kind": storageStoreKind = needVal(i, "--storage-store-kind")
    of "--openmetrics-port":
      try:
        omPort = uint16(parseInt(needVal(i, "--openmetrics-port")))
      except ValueError as e:
        die("bad --openmetrics-port: " & e.msg)
    of "--android-transport":
      androidTransport = true
    of "--endpoint-dir":
      endpointDir = Opt.some(needVal(i, "--endpoint-dir"))
    else:
      die("unknown option: " & a[i])
    inc i

  if outPath.len == 0 or base.len == 0 or storagePkg.len == 0 or deliveryPkg.len == 0 or
      rlnPkg.len == 0 or omPkg.len == 0 or fetchCddl.len == 0 or metricsCddl.len == 0:
    die("missing required arguments")

  let
    fetchDoc = readFile(fetchCddl)
    metricsDoc = readFile(metricsCddl)
    fetchRoot = rootOf(fetchCddl)
    metricsRoot = rootOf(metricsCddl)
    storagePrimary = rootOf(storagePkg / "storage_module.cddl", [fetchDoc, metricsDoc])
    deliveryPrimary = rootOf(deliveryPkg / "delivery_module.cddl", [metricsDoc])
    rlnPrimary = rootOf(rlnPkg / "rln_module.cddl")
    omPrimary = rootOf(omPkg / "openmetrics_module.cddl")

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
    authority: Opt.some(LcnOrchestratorTarget(module: "logos_capability_authority", instance: "ca")),
    defaults: Opt.some(@[
      LcnOrchestratorDefault(module: "demo_module", instance: "demo"),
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
      instance: "ca",
      module: "logos_capability_authority",
      implementation: staticImpl("logos_capability_authority"),
      state_assignment: Opt.some("ca"),
    ),
    LcnAppModule(
      instance: "demo",
      module: "demo_module",
      implementation: staticImpl("demo_module"),
      state_assignment: Opt.some("demo"),
    ),
    entry(
      "storage", "storage_module", storagePkg,
      storagePrimary,
      ascending(fetchRoot, metricsRoot),
      storageValue(listenIp, storageExtIp, storageBootstrap, storageStoreKind),
    ),
    entry(
      "delivery", "delivery_module", deliveryPkg,
      deliveryPrimary,
      ascending(metricsRoot),
      deliveryValue(listenIp, deliveryPeer),
    ),
    entry(
      "rln", "rln_module", rlnPkg,
      rlnPrimary, @[], rlnValue(),
    ),
    entry(
      "openmetrics", "openmetrics_module", omPkg,
      omPrimary, @[], openmetricsValue(omPort),
    ),
  ]

  let policy = LcnAppPolicy(
    kind: LcnAppPolicyKind.Capability_authority,
    arm_Capability_authority: LcnAppPolicyARCapabilityAuthorityMap(
      authority: "ca",
      policy: authorityPolicy(
        orchSettings, storagePrimary, deliveryPrimary, rlnPrimary, omPrimary, metricsRoot
      ),
    ),
  )

  var cfg = LcnAppConfig(
    runtime: LcnAppRuntime(
      work_dir: base / "work",
      store_dir: Opt.some(base / "store"),
      state_root: Opt.some(base / "state"),
      endpoint_dir: endpointDir,
    ),
    policy: policy,
    orchestration: "orch",
    builtin_orchestrator: Opt.some(true),
    modules: modules,
  )
  if androidTransport:
    # [Fable ruling 2026-12-05; G925] Keep one transported route in the Android demo config
    # so logos.local.unix-stream stays exercised inside the Android app process.
    cfg.routing = Opt.some(@[
      LcnAppRoutingRule(
        caller: Opt.some("demo_module"),
        callee: "openmetrics_module",
        mode: LcnAppRoutingRuleModeChoice(kind: LcnAppRoutingRuleModeChoiceKind.Local_transport),
      )
    ])

  let bytes = cfg.encode.valueOr:
    die("encode app-config: " & error)
  var text = newString(bytes.len)
  for idx, b in bytes:
    text[idx] = char(b)
  writeFile(outPath, text)
  echo "demo-config ", outPath, ": ", bytes.len,
    " bytes, builtin_orchestrator=true, policy=capability-authority",
    ", listen_ip=", listenIp,
    ", openmetrics_port=", omPort,
    ", android_transport=", androidTransport

main()
