"""checks.<system>.static-table (mobile plan M2.1): writes the
logos-core-nim.app-config.v1 documents static_table_host.c runs with, as deterministic
CBOR (map keys in bytewise order of their encodings), and prints the instances of a
runtime-state.cbor snapshot.

  static_table_cbor.py config OUT BASE ORCH METER_BINDING GREETER_BINDING
  static_table_cbor.py state FILE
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


def enc(v):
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


def dec(b, i=0):
    ib = b[i]
    major, ai = ib >> 5, ib & 31
    i += 1
    if ai < 24:
        n = ai
    elif ai in (24, 25, 26, 27):
        size = 1 << (ai - 24)
        n = int.from_bytes(b[i : i + size], "big")
        i += size
    else:
        raise ValueError("indefinite or reserved length")
    if major == 0:
        return n, i
    if major == 1:
        return -1 - n, i
    if major == 2:
        return b[i : i + n].hex(), i + n
    if major == 3:
        return b[i : i + n].decode(), i + n
    if major == 4:
        out = []
        for _ in range(n):
            x, i = dec(b, i)
            out.append(x)
        return out, i
    if major == 5:
        out = {}
        for _ in range(n):
            k, i = dec(b, i)
            x, i = dec(b, i)
            out[k] = x
        return out, i
    if major == 6:
        x, i = dec(b, i)
        return {"tag": n, "value": x}, i
    if major == 7:
        return {20: False, 21: True, 22: None}[ai], i
    raise ValueError(major)


def module(instance, name, binding):
    return {
        "instance": instance,
        "module": name,
        "implementation": {"strategy": "direct_static", "binding": binding},
    }


def main():
    if sys.argv[1] == "config":
        out, base, orch, meter, greeter = sys.argv[2:7]
        doc = {
            "runtime": {"work_dir": base + "/work", "store_dir": base + "/store"},
            "policy": {"kind": "allow-all"},
            "orchestration": orch,
            "modules": [
                module("meter-1", "meter_module", meter),
                module("greeter-1", "greeter_module", greeter),
            ],
        }
        with open(out, "wb") as f:
            f.write(enc(doc))
        print("config " + out + ": " + json.dumps(doc, sort_keys=True))
    elif sys.argv[1] == "state":
        data = open(sys.argv[2], "rb").read()
        v, end = dec(data)
        assert end == len(data)
        for inst in v["instances"]:
            print(
                "instance %s: module %s, implementation %s, state %s, intent %s"
                % (
                    inst["instance"],
                    inst["record"]["module"],
                    json.dumps(inst["record"]["implementation"], sort_keys=True),
                    inst["state"],
                    inst["intent"],
                )
            )
    else:
        sys.exit(2)


main()
