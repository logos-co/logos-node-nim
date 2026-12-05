## peer-config: the daemon configuration of the M2.2 spike's second node (mobile plan §5 steps 3
## and 8): logosd hosting delivery_module and storage_module, as lcn-node hosts them
## (`hosted_dynamic`, process placement), policy allow-all [IMPL], both started by logosd's
## orchestration.
##
## - delivery: lcn-node's standalone value (loopback, QUIC, no RLN, no discovery);
## - storage: lcn-node's devnet value (loopback, `extip` 127.0.0.1, no bootstrap) with one import
##   root, the directory the object the spike fetches over the network is uploaded from.
##
##   peer-config OUT DELIVERY_PKG STORAGE_PKG MODULE_HOST FETCH_CDDL METRICS_CDDL IMPORT_ROOT

import std/os
import results
import logos_sdk_common/cbor
import nodelib
import logos_daemon/[daemon_config_types, sessioninit]
from logos_core/permissions import HostAmbient, HostAmbientConstraints

proc main() =
  let a = commandLineParams()
  if a.len != 7:
    die("OUT DELIVERY_PKG STORAGE_PKG MODULE_HOST FETCH_CDDL METRICS_CDDL IMPORT_ROOT")
  let (outPath, pkg, storagePkg, moduleHost) = (a[0], a[1], a[2], a[3])
  let (fetchCddl, metricsCddl, importRoot) = (a[4], a[5], a[6])
  let metricsDoc = readFile(metricsCddl)
  let fetchDoc = readFile(fetchCddl)
  var storageImplements = @[commitment(rootOf(fetchCddl)), commitment(rootOf(metricsCddl))]
  if cmpBytes(storageImplements[0].schema_root, storageImplements[1].schema_root) > 0:
    swap(storageImplements[0], storageImplements[1])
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
      ),
      LcnAppModule(
        instance: StorageInstance,
        module: StorageModule,
        implementation:
          hosted(artifact(StorageModule, libPath(storagePkg, "logos_storage_module"))),
        primary_contract: Opt.some(
          commitment(rootOf(storagePkg / "storage_module.cddl", [fetchDoc, metricsDoc]))
        ),
        implements: Opt.some(storageImplements),
        configuration: Opt.some(readBytes(storagePkg / "configuration-declaration.cbor")),
        provisioned_configuration: Opt.some(storageConfigCbor(importRoots = [importRoot])),
        state_assignment: Opt.some(StorageInstance),
      ),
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
          ),
          LcnAppInitialSettings(
            module: StorageModule,
            permissions: @[
              LcnAppPermissionSetting(
                permission: HostAmbient, constraints: HostAmbientConstraints
              )
            ],
          ),
        ]
      )
    )
  )
  dc.orchestration =
    Opt.some(LcnDcOrchestration(start: Opt.some(@[DeliveryInstance, StorageInstance])))
  let bytes = encode(dc).valueOr:
    die("the daemon configuration does not encode: " & error)
  var text = newString(bytes.len)
  for i, b in bytes:
    text[i] = char(b)
  writeFile(outPath, text)

main()
