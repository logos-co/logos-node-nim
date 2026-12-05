## peer-config: the daemon configuration of the M2.2 spike's second delivery node (mobile
## plan §5 step 3): logosd hosting delivery_module alone, as lcn-node hosts it
## (`hosted_dynamic`, process placement, lcn-node's standalone value: loopback, QUIC, no RLN,
## no discovery), policy allow-all [IMPL], started by logosd's orchestration.
##
##   peer-config OUT DELIVERY_PKG MODULE_HOST METRICS_CDDL

import std/os
import results
import nodelib
import logos_daemon/[daemon_config_types, sessioninit]
from logos_core/permissions import HostAmbient, HostAmbientConstraints

proc main() =
  let a = commandLineParams()
  if a.len != 4:
    die("OUT DELIVERY_PKG MODULE_HOST METRICS_CDDL")
  let (outPath, pkg, moduleHost, metricsCddl) = (a[0], a[1], a[2], a[3])
  let metricsDoc = readFile(metricsCddl)
  var dc = defaultDaemonConfig("assigned-by-init")
  dc.policy = LcnDcPolicy(
    kind: LcnDcPolicyKind.Allow_all, arm_Allow_all: LcnDcPolicyARAllowAllMap()
  )
  dc.runtime.module_host = Opt.some(moduleHost)
  dc.modules = Opt.some(
    @[
      LcnAppModule(
        instance: DeliveryInstance,
        module: DeliveryModule,
        implementation:
          hosted(artifact(DeliveryModule, libPath(pkg, "logos_delivery_module"))),
        primary_contract:
          Opt.some(commitment(rootOf(pkg / "delivery_module.cddl", [metricsDoc]))),
        implements: Opt.some(@[commitment(rootOf(metricsCddl))]),
        configuration: Opt.some(readBytes(pkg / "configuration-declaration.cbor")),
        provisioned_configuration: Opt.some(deliveryStandaloneConfigCbor()),
        state_assignment: Opt.some(DeliveryInstance),
      )
    ]
  )
  dc.permissions = Opt.some(
    LcnDcPermissions(
      initial: Opt.some(
        @[
          LcnAppInitialSettings(
            module: DeliveryModule,
            permissions: @[
              LcnAppPermissionSetting(
                permission: HostAmbient, constraints: HostAmbientConstraints
              )
            ],
          )
        ]
      )
    )
  )
  dc.orchestration =
    Opt.some(LcnDcOrchestration(start: Opt.some(@[DeliveryInstance])))
  let bytes = encode(dc).valueOr:
    die("the daemon configuration does not encode: " & error)
  var text = newString(bytes.len)
  for i, b in bytes:
    text[i] = char(b)
  writeFile(outPath, text)

main()
