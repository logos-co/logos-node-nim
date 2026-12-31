#!/usr/bin/env python3
"""same_rules.py CONFIG NEEDS rules|operators

The guide's generator writes some rules by hand. NEEDS is what `lcn-app-config bridge` writes for the same module. For
each subject in it (its `rules`, or those that it asks of the other Runtime's operator), the app configuration CONFIG has
exactly the same rules: none is missing, none is wider, and there is no other.
"""

import json
import sys


def decode(data, at=0):
    """One value of deterministic CBOR, as JSON can print it, and where it ends."""
    major, value = data[at] >> 5, data[at] & 31
    at += 1
    if major == 7:
        return {20: False, 21: True, 22: None}[value], at
    if value >= 24:
        size = 1 << (value - 24)
        value, at = int.from_bytes(data[at : at + size], "big"), at + size
    if major == 0:
        return value, at
    if major == 1:
        return -1 - value, at
    if major == 2:
        return "h'" + data[at : at + value].hex() + "'", at + value
    if major == 3:
        return data[at : at + value].decode(), at + value
    if major == 4:
        items = []
        for _ in range(value):
            item, at = decode(data, at)
            items.append(item)
        return items, at
    if major == 5:
        entries = {}
        for _ in range(value):
            key, at = decode(data, at)
            entries[key], at = decode(data, at)
        return entries, at
    raise SystemExit(f"same_rules.py: CBOR of major type {major}")


def read(path):
    with open(path, "rb") as f:
        return decode(f.read())[0]


config, needs, part = read(sys.argv[1]), read(sys.argv[2]), sys.argv[3]
wanted = needs["rules"] if part == "rules" else [r for o in needs["operators"] for r in o["rules"]]
subjects = [r["subject"] for r in wanted]
found = [r for r in config["policy"]["policy"]["rules"] if r["subject"] in subjects]
missing = [r for r in wanted if r not in found]
other = [r for r in found if r not in wanted]
for what, rules in (("MISSING", missing), ("NOT ASKED FOR", other)):
    for rule in rules:
        print(what, json.dumps(rule, indent=1, sort_keys=True))
if not wanted or missing or other:
    raise SystemExit(f"RED the rules of {sys.argv[1]} against {part} of {sys.argv[2]}")
print(f"GREEN {len(wanted)} rules are those of lcn-app-config")
