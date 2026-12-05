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

  mobile_config.py OUT BASE METER_COMMITMENT_HEX GREETER_COMMITMENT_HEX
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


def main():
    out, base, meter, greeter = sys.argv[1:5]
    doc = {
        "runtime": {"work_dir": base + "/work", "store_dir": base + "/store"},
        "policy": {"kind": "allow-all"},
        "orchestration": "spike",
        "modules": [
            module("spike", "spike_module"),
            module("meter-1", "meter_module", meter),
            module("greeter-1", "greeter_module", greeter),
        ],
    }
    with open(out, "wb") as f:
        f.write(enc(doc))
    print("app-config " + out + ": " + json.dumps(doc, sort_keys=True, default=bytes.hex))


main()
