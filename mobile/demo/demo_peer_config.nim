## demo_peer_config.nim: configures the host machine's desktop peer logosd (hosting
## delivery_module + storage_module) for the M2.7 Android & iOS acceptance runs (§5 steps 3, 8).
##
## Supports `--storage-extip` (10.0.2.2 for Android emulator NAT; 127.0.0.1 for iOS Simulator).
##
## Usage:
##   demo-peer-config --out PATH --delivery-pkg DIR --storage-pkg DIR --module-host PATH \
##     --fetch-cddl PATH --metrics-cddl PATH --import-root DIR \
##     [--listen-ip IP] [--storage-extip IP]

import std/os
import results
import logos_sdk_common/cbor
import nodelib
import logos_daemon/[daemon_config_types, sessioninit]
from logos_core/permissions import HostAmbient, HostAmbientConstraints

proc storagePeerConfig(listenIp, extIp, importRoot: string): seq[byte] =
  encodeCbor(
    cborMap(
      (
        cbor"network",
        cborMap(
          (cbor"listen_ip", cbor(listenIp)),
          (cbor"listen_port", cbor(0'u64)),
          (cbor"nat", cborMap((cbor"extip", cbor(extIp)))),
        ),
      ),
      (cbor"files", cborMap((cbor"import_roots", cborArray(cbor(importRoot))))),
      (cbor"log", cborMap((cbor"level", cbor"info"))),
    )
  )

proc deliveryPeerConfig(listenIp: string): seq[byte] =
  encodeCbor(
    cborMap(
      (cbor"listen_ip", cbor(listenIp)),
      (cbor"tcp_port", cbor(0'u64)),
      (cbor"quic", cbor(true)),
      (cbor"discv5", cbor(false)),
      (cbor"discovery", cbor"none"),
      (cbor"mix", cbor(false)),
      (cbor"dns_name_servers", cborArray(cbor"127.0.0.1")),
      (cbor"log_level", cbor"info"),
    )
  )

proc main() =
  let a = commandLineParams()
  var
    outPath = ""
    deliveryPkg = ""
    storagePkg = ""
    moduleHost = ""
    fetchCddl = ""
    metricsCddl = ""
    importRoot = ""
    listenIp = "127.0.0.1"
    storageExtIp = "127.0.0.1"

  proc needVal(idx: var int, flag: string): string =
    inc idx
    if idx >= a.len:
      die(flag & " requires a value")
    a[idx]

  var i = 0
  while i < a.len:
    case a[i]
    of "--out": outPath = needVal(i, "--out")
    of "--delivery-pkg": deliveryPkg = needVal(i, "--delivery-pkg")
    of "--storage-pkg": storagePkg = needVal(i, "--storage-pkg")
    of "--module-host": moduleHost = needVal(i, "--module-host")
    of "--fetch-cddl": fetchCddl = needVal(i, "--fetch-cddl")
    of "--metrics-cddl": metricsCddl = needVal(i, "--metrics-cddl")
    of "--import-root": importRoot = needVal(i, "--import-root")
    of "--listen-ip": listenIp = needVal(i, "--listen-ip")
    of "--storage-extip": storageExtIp = needVal(i, "--storage-extip")
    else:
      die("unknown option: " & a[i])
    inc i

  if outPath.len == 0 or deliveryPkg.len == 0 or storagePkg.len == 0 or
      moduleHost.len == 0 or fetchCddl.len == 0 or metricsCddl.len == 0 or
      importRoot.len == 0:
    die("missing required arguments")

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
          hosted(artifact(DeliveryModule, libPath(deliveryPkg, "logos_delivery_module"))),
        primary_contract:
          Opt.some(commitment(rootOf(deliveryPkg / "delivery_module.cddl", [metricsDoc]))),
        implements: Opt.some(@[commitment(rootOf(metricsCddl))]),
        configuration: Opt.some(readBytes(deliveryPkg / "configuration-declaration.cbor")),
        provisioned_configuration: Opt.some(deliveryPeerConfig(listenIp)),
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
        provisioned_configuration:
          Opt.some(storagePeerConfig(listenIp, storageExtIp, importRoot)),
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
  for idx, b in bytes:
    text[idx] = char(b)
  writeFile(outPath, text)

main()
