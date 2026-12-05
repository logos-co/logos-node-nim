"""mobile_config.py (mobile plan M2.2, the emulator and the simulator): the
logos-core-nim.app-config.v1 document spike_mobile_host runs with, as deterministic CBOR
(map keys in bytewise order of their encodings), the shape lcn-node's M2.1 check writes
(tests/static_table_cbor.py): three `direct_static` instances, each bound to the table of
its module's name; spike_module's instance `spike` is the orchestration; policy allow-all
[IMPL]. BASE is the directory the Runtime works and stores in, on the device.

meter-1 and greeter-1 also state their primary contracts: the Runtime takes a route's
candidates from the instances' records, their primary contract, implemented and extended
interfaces (RUNTIME l.1368; engine `expects`), so an instance that states none is no
candidate for any route. Each is a `logos.schema_commitment` as deterministic CBOR, in hex,
from `contract-root --commitment`, and goes into the document as it is.

  mobile_config.py OUT BASE METER_COMMITMENT_HEX GREETER_COMMITMENT_HEX [OPTION...]

  --transport          one routing rule: spike_module's route to meter_module uses local
                       transport (RUNTIME l.846-856; G254), as core's test_transported does;
  --endpoint-dir DIR   runtime.endpoint_dir (default: the Runtime's, WORK/endpoints);
  --authority          the policy is `capability-authority` instead of allow-all: the
                       Capability Authority instance `ca` (the library's own direct_static
                       binding), and a policy that lets `spike` start and query meter-1 and
                       greeter-1 and use their two routes, and nothing else
                       (docs/AUTHORITY-POLICY.md). spike_module starts `ca` first.
"""

import json
import struct
import sys


def head(major, n):
    if n < 24:
        return bytes([major << 5 | n])
    for ai, fmt in ((24, ">B"), (25, ">H"), (26, ">I"), (27, ">Q")):
        if n < 1 << (8 * struct.calcsize(fmt)):
            return bytes([major << 5 | ai]) + struct.pack(fmt, n)
    raise ValueError(n)


class Raw(bytes):
    """An item already encoded as deterministic CBOR."""


def enc(v):
    if isinstance(v, Raw):
        return bytes(v)
    if isinstance(v, bool):
        return b"\xf5" if v else b"\xf4"
    if isinstance(v, int):
        return head(0, v)
    if isinstance(v, str):
        b = v.encode()
        return head(3, len(b)) + b
    if isinstance(v, bytes):
        return head(2, len(v)) + v
    if isinstance(v, list):
        return head(4, len(v)) + b"".join(enc(x) for x in v)
    if isinstance(v, dict):
        items = sorted((enc(k), enc(x)) for k, x in v.items())
        return head(5, len(items)) + b"".join(k + x for k, x in items)
    raise TypeError(v)


def module(instance, name, commitment=None):
    m = {
        "instance": instance,
        "module": name,
        "implementation": {"strategy": "direct_static", "binding": name},
    }
    if commitment is not None:
        m["primary_contract"] = Raw(bytes.fromhex(commitment))
    return m


def cset(items):
    """A set as the authority's policy takes it: ascending by deterministic-CBOR bytes."""
    return sorted(items, key=enc)


def authority_policy(meter, greeter):
    route = ["call", "establish-route", "renew-route"]
    return {
        "format": "logos-core-nim.authority-policy.v1",
        "source": "m22-spike.phone",
        "rules": cset(
            [
                # The authority's own notifications (AUTHORITY-POLICY.md, "Explicit permissions").
                {
                    "kind": "allow",
                    "subject": {"modules": ["logos_capability_authority"]},
                    "scopes": [
                        {
                            "kind": "provider-access",
                            "contract": "capability-authority",
                            "actions": ["publish-event"],
                            "access": {"publish_events": ["observed_change"]},
                        }
                    ],
                },
                # The orchestration. Runtime Control: a lifecycle or observation request names
                # its target's module beside the instance, and only targets naming modules alone
                # cover it (AUTHORITY-POLICY.md, G295); establish_route, renew_route and
                # close_route name no instance or a route, which no targets cover. Execution: the
                # two example modules, in direct mode.
                {
                    "kind": "allow",
                    "subject": {"instances": ["spike"]},
                    "scopes": cset(
                        [
                            {
                                "kind": "runtime-control",
                                "methods": cset(["get_readiness", "start_module"]),
                                "targets": {
                                    "modules": cset(
                                        ["greeter_module", "logos_capability_authority", "meter_module"]
                                    )
                                },
                            },
                            {
                                "kind": "runtime-control",
                                "methods": cset(["close_route", "establish_route", "renew_route"]),
                            },
                            {
                                "kind": "module-execution",
                                "targets": {"modules": cset(["greeter_module", "meter_module"])},
                                "actions": cset(["start", "stop"]),
                                "modes": ["direct"],
                            },
                        ]
                    ),
                },
                # The two routes, each to its one provider. A discovery names the contract and
                # no provider, so it has a pattern of its own.
                {
                    "kind": "allow",
                    "subject": {"instances": ["spike"]},
                    "scopes": cset(
                        [
                            {
                                "kind": "provider-access",
                                "contract": Raw(bytes.fromhex(meter)),
                                "actions": ["discover"],
                            },
                            {
                                "kind": "provider-access",
                                "contract": Raw(bytes.fromhex(meter)),
                                "actions": cset(route),
                                "providers": {"instances": ["meter-1"]},
                            },
                            {
                                "kind": "provider-access",
                                "contract": Raw(bytes.fromhex(greeter)),
                                "actions": ["discover"],
                            },
                            {
                                "kind": "provider-access",
                                "contract": Raw(bytes.fromhex(greeter)),
                                "actions": cset(route),
                                "providers": {"instances": ["greeter-1"]},
                            },
                        ]
                    ),
                },
            ]
        ),
    }


def main():
    out, base, meter, greeter = sys.argv[1:5]
    opts = sys.argv[5:]
    runtime = {"work_dir": base + "/work", "store_dir": base + "/store"}
    modules = [
        module("spike", "spike_module"),
        module("meter-1", "meter_module", meter),
        module("greeter-1", "greeter_module", greeter),
    ]
    policy = {"kind": "allow-all"}
    doc = {"orchestration": "spike"}
    i = 0
    while i < len(opts):
        o = opts[i]
        if o == "--transport":
            doc["routing"] = [
                {"caller": "spike_module", "callee": "meter_module", "mode": "local-transport"}
            ]
        elif o == "--endpoint-dir":
            i += 1
            runtime["endpoint_dir"] = opts[i]
        elif o == "--authority":
            runtime["state_root"] = base + "/state"
            ca = module("ca", "logos_capability_authority")
            ca["state_assignment"] = "ca"
            modules.append(ca)
            policy = {
                "kind": "capability-authority",
                "authority": "ca",
                "policy": authority_policy(meter, greeter),
            }
        else:
            raise SystemExit("mobile_config.py: unknown option " + o)
        i += 1
    doc.update({"runtime": runtime, "policy": policy, "modules": modules})
    with open(out, "wb") as f:
        f.write(enc(doc))
    print("app-config " + out + ": " + json.dumps(doc, sort_keys=True, default=bytes.hex))


main()
