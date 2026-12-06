## mobile-config (mobile plan M2.2 + C1 stage 2, the emulator and the simulator): the
## logos-core-nim.app-config.v1 document spike_mobile_host runs with, built by Nim code against
## the same logos-core-nim revision as liblogos_runtime (G955, [K9]):
##
## - `builtin_orchestrator: true` (G954) with orchestration instance `orch` on `lcn_orchestrator`,
##   its declaration (`orchestratorDeclaration`, P3), provisioned settings (`encodeSettings`, P4,
##   carrying `"disabled"` restart overrides for `storage`, `delivery` and `rln`, G956) and,
##   under `--authority`, its grants (`orchestratorNeeds`, P5);
## - three `direct_static` module instances (`spike`, `meter-1`, `greeter-1`), each bound to the
##   table of its module's name; `spike` holds no `start_module` or `module-execution` grant.
##
##   mobile-config OUT BASE METER_COMMITMENT_HEX GREETER_COMMITMENT_HEX [OPTION...]
##
##   --transport          one routing rule: spike_module's route to meter_module uses local
##                        transport (RUNTIME l.846-856; G254), as core's test_transported does;
##   --endpoint-dir DIR   runtime.endpoint_dir (default: the Runtime's, WORK/endpoints);
##   --authority          the policy is `capability-authority` instead of allow-all: the
##                        Capability Authority instance `ca` (the library's own direct_static
##                        binding), started first by `orch`, and a policy granting `orch` its
##                        `orchestratorNeeds` and `spike` only `get_readiness` and the two routes
##                        (docs/AUTHORITY-POLICY.md).

import std/[algorithm, os, strutils]
import results
import logos_sdk_common/cbor
import logos_core/orchestration
import logos_core/runtime/host_config_types

proc die(msg: string) {.noreturn.} =
  stderr.writeLine("mobile-config: " & msg)
  quit(1)

proc cmpBytes(x, y: seq[byte]): int =
  for i in 0 ..< min(x.len, y.len):
    if x[i] != y[i]:
      return cmp(int(x[i]), int(y[i]))
  cmp(x.len, y.len)

proc cset[T](xs: openArray[T]): seq[T] =
  ## A set as the authority's policy takes it: ascending by deterministic-CBOR bytes.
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

proc parseHexBytes(hex: string): seq[byte] =
  let s = hex.strip()
  if s.len == 0 or (s.len mod 2) != 0:
    die("bad hex: " & hex)
  result = newSeq[byte](s.len div 2)
  for i in 0 ..< result.len:
    try:
      result[i] = byte(parseHexInt(s[2 * i .. 2 * i + 1]))
    except ValueError as e:
      die("bad hex: " & e.msg)

proc decodeCommitment(hex: string): SchemaCommitment =
  let bytes = parseHexBytes(hex)
  SchemaCommitment.decode(bytes).valueOr:
    die("bad schema_commitment: " & error)

proc staticImpl(binding: string): LcnAppImplementation =
  LcnAppImplementation(
    kind: LcnAppImplementationKind.Direct_static,
    arm_Direct_static: LcnAppImplementationARDirectStaticMap(binding: binding),
  )

proc staticModule(
    instance, name: string,
    commitment = Opt.none(SchemaCommitment),
    stateAssignment = Opt.none(string),
): LcnAppModule =
  LcnAppModule(
    instance: instance,
    module: name,
    implementation: staticImpl(name),
    primary_contract: commitment,
    state_assignment: stateAssignment,
  )

proc declName(name: string): LcnApDecl =
  LcnApDecl(kind: LcnApDeclKind.Tstr, arm_Tstr: name)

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

proc exactContract(c: SchemaCommitment): LcnApProviderAccessContractChoice =
  LcnApProviderAccessContractChoice(
    kind: LcnApProviderAccessContractChoiceKind.logos_Schema_commitment,
    arm_logos_Schema_commitment: c,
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

proc authorityPolicy(
    orchSettings: OrchestratorSettings,
    meter, greeter: SchemaCommitment,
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

  let routeActions = [
    LcnApActionKind.Call,
    LcnApActionKind.Establish_route,
    LcnApActionKind.Renew_route,
  ]
  let rules = @[
    # The authority's own notifications (AUTHORITY-POLICY.md, "Explicit permissions").
    allowRule(
      LcnApSubject(modules: Opt.some(@["logos_capability_authority"])),
      [
        paScope(
          LcnApProviderAccessContractChoice(
            kind: LcnApProviderAccessContractChoiceKind.Capability_authority
          ),
          [LcnApActionKind.Publish_event],
          access = Opt.some(LcnApAccess(publish_events: Opt.some(@[declName("observed_change")]))),
        )
      ],
    ),
    # The built-in orchestrator's grants from orchestratorNeeds(s) (P5): its Runtime Control
    # methods (with subscriptions) and direct execution of the instances it starts.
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
    # spike_module: observation (get_readiness) and route control only — no start_module and
    # no module-execution grant.
    allowRule(
      LcnApSubject(instances: Opt.some(@["spike"])),
      [
        rcScope(
          methods = Opt.some(@[declName("get_readiness")]),
          targets =
            Opt.some(LcnApSelector(modules: Opt.some(csetStrings(["greeter_module", "meter_module"])))),
        ),
        rcScope(
          methods = Opt.some(
            cset([declName("close_route"), declName("establish_route"), declName("renew_route")])
          )
        ),
      ],
    ),
    # The two routes, each to its one provider. A discovery names the contract and no provider,
    # so it has a pattern of its own.
    allowRule(
      LcnApSubject(instances: Opt.some(@["spike"])),
      [
        paScope(exactContract(meter), [LcnApActionKind.Discover]),
        paScope(
          exactContract(meter),
          routeActions,
          providers = Opt.some(LcnApSelector(instances: Opt.some(@["meter-1"]))),
        ),
        paScope(exactContract(greeter), [LcnApActionKind.Discover]),
        paScope(
          exactContract(greeter),
          routeActions,
          providers = Opt.some(LcnApSelector(instances: Opt.some(@["greeter-1"]))),
        ),
      ],
    ),
  ]
  LcnAuthorityPolicy(source: "m22-spike.phone", rules: cset(rules))

proc main() =
  let a = commandLineParams()
  if a.len < 4:
    die("usage: mobile-config OUT BASE METER_COMMITMENT_HEX GREETER_COMMITMENT_HEX [OPTION...]")
  let (outPath, base) = (a[0], a[1])
  let meter = decodeCommitment(a[2])
  let greeter = decodeCommitment(a[3])

  var
    useTransport = false
    endpointDir = Opt.none(string)
    useAuthority = false

  var i = 4
  while i < a.len:
    case a[i]
    of "--transport":
      useTransport = true
    of "--endpoint-dir":
      inc i
      if i >= a.len:
        die("--endpoint-dir needs a path")
      endpointDir = Opt.some(a[i])
    of "--authority":
      useAuthority = true
    else:
      die("unknown option " & a[i])
    inc i

  let disabled = LcnOrchestratorRestart(
    kind: LcnOrchestratorRestartKind.Disabled,
    arm_Disabled: LcnOrchestratorRestartARDisabledMap(),
  )
  var orchSettings = OrchestratorSettings(
    defaults: Opt.some(@[
      LcnOrchestratorDefault(module: "spike_module", instance: "spike"),
      LcnOrchestratorDefault(module: "meter_module", instance: "meter-1"),
      LcnOrchestratorDefault(module: "greeter_module", instance: "greeter-1"),
    ]),
    overrides: Opt.some(@[
      LcnOrchestratorOverride(instance: "storage", restart: disabled),
      LcnOrchestratorOverride(instance: "delivery", restart: disabled),
      LcnOrchestratorOverride(instance: "rln", restart: disabled),
    ]),
  )
  if useAuthority:
    orchSettings.authority =
      Opt.some(LcnOrchestratorTarget(module: "logos_capability_authority", instance: "ca"))

  let orchDecl = orchestratorDeclaration().valueOr:
    die("orchestratorDeclaration: " & error)
  let orchValue = encodeSettings(orchSettings).valueOr:
    die("encodeSettings: " & error)

  var modules = @[
    LcnAppModule(
      instance: "orch",
      module: OrchestratorModule,
      implementation: staticImpl(OrchestratorBinding),
      configuration: Opt.some(orchDecl),
      provisioned_configuration: Opt.some(orchValue),
      state_assignment: Opt.some("orch"),
    ),
    staticModule("spike", "spike_module"),
    staticModule("meter-1", "meter_module", Opt.some(meter)),
    staticModule("greeter-1", "greeter_module", Opt.some(greeter)),
  ]
  var policy = LcnAppPolicy(
    kind: LcnAppPolicyKind.Allow_all, arm_Allow_all: LcnAppPolicyARAllowAllMap()
  )
  if useAuthority:
    modules.add staticModule(
      "ca", "logos_capability_authority", stateAssignment = Opt.some("ca")
    )
    policy = LcnAppPolicy(
      kind: LcnAppPolicyKind.Capability_authority,
      arm_Capability_authority: LcnAppPolicyARCapabilityAuthorityMap(
        authority: "ca",
        policy: authorityPolicy(orchSettings, meter, greeter),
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
  if useTransport:
    cfg.routing = Opt.some(@[
      LcnAppRoutingRule(
        caller: Opt.some("spike_module"),
        callee: "meter_module",
        mode: LcnAppRoutingRuleModeChoice(kind: LcnAppRoutingRuleModeChoiceKind.Local_transport),
      )
    ])

  let bytes = cfg.encode.valueOr:
    die("encode app-config: " & error)
  var text = newString(bytes.len)
  for idx, b in bytes:
    text[idx] = char(b)
  writeFile(outPath, text)
  echo "app-config ", outPath, ": ", bytes.len,
    " bytes, builtin_orchestrator=true, orchestration=orch, policy=",
    (if useAuthority: "capability-authority" else: "allow-all"),
    ", transport=", (if useTransport: "local-transport" else: "direct"),
    ", overrides=disabled(storage,delivery,rln)"

main()
