"""Runs `own-rules-reader` on the cases of `own_rules_cases.json`, for each repository
that builds it. It needs no Runtime, no package and no contract's file.

  own_rules_check.py READER [--logosctl LOGOSCTL [--contract FILE.lcnbd]]

With `logosctl`, each line that has commands is run on an empty policy, its rule is given
back to the reader, and the line that comes out has to give the same rule again. With a
contract's file too, a line gives the same rule by the file and by the names alone.
"""

import argparse
import hashlib
import json
import os
import stat
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
SECRET = "HUSH"  # stands in the cases for what no output may have
failed = []
checks = 0


def want(cond, what):
    global checks
    checks += 1
    if not cond:
        failed.append(what)
        print("own_rules_check: " + what, file=sys.stderr)


def fits(given, wanted, place=""):
    """What differs: an object may have more fields than `wanted`, nothing else more.
    An object {"part": "…"} stands for a text that has this in it."""
    if isinstance(wanted, dict) and set(wanted) == {"part"}:
        if isinstance(given, str) and wanted["part"] in given:
            return None
        return f"{place} is {given!r}, without {wanted['part']!r}"
    if isinstance(wanted, dict) and isinstance(given, dict):
        for k, v in wanted.items():
            if k not in given:
                return f"{place}.{k} is missing"
            its = fits(given[k], v, f"{place}.{k}")
            if its:
                return its
        return None
    if isinstance(wanted, list) and isinstance(given, list):
        if len(wanted) != len(given):
            return f"{place} is {given!r}, not {wanted!r}"
        for i, v in enumerate(wanted):
            its = fits(given[i], v, f"{place}[{i}]")
            if its:
                return its
        return None
    return None if given == wanted else f"{place} is {given!r}, not {wanted!r}"


class Reader:
    def __init__(self, program):
        self.program = program

    def raw(self, call, text):
        p = subprocess.run([self.program, call], input=text, capture_output=True)
        want(p.stderr == b"", f"{call}: stderr has {p.stderr!r}")
        want(p.stdout.count(b"\n") == 1, f"{call}: the answer is not one line")
        want(SECRET.encode() not in p.stdout, f"{call}: a value is shown: {p.stdout!r}")
        return p.returncode, json.loads(p.stdout)

    def __call__(self, call, **fields):
        return self.raw(call, json.dumps({"form": 1, **fields}).encode())


# CBOR as a policy has it ------------------------------------------------------------------


def item(b, i):
    """Where the item at `i` ends, and the items in it."""
    major, n = b[i] >> 5, b[i] & 31
    i += 1
    if n > 23:
        size = 1 << (n - 24)
        n, i = int.from_bytes(b[i : i + size], "big"), i + size
    if major in (2, 3):
        return i + n, []
    parts = []
    for _ in range({4: n, 5: 2 * n}.get(major, 0)):
        end, _ = item(b, i)
        parts.append(b[i:end])
        i = end
    return i, parts


def rules_of(policy):
    _, parts = item(policy, 0)
    for k, v in zip(parts[::2], parts[1::2]):
        if k == b"\x65rules":
            return item(v, 0)[1]
    return []


def main():
    args = argparse.ArgumentParser()
    args.add_argument("reader")
    args.add_argument("--logosctl")
    args.add_argument("--contract")
    args = args.parse_args()
    reader = Reader(args.reader)
    with open(os.path.join(HERE, "own_rules_cases.json"), encoding="utf-8") as f:
        cases = json.load(f)
    base = tempfile.mkdtemp(prefix="own-rules-")
    base = os.path.realpath(base)
    path = os.path.join(base, "own-changes")
    call = {"caller": "Logos Test", "table": cases["table"]}

    def write(text, mode=0o600):
        if os.path.exists(path):
            os.remove(path)
        with open(path, "wb") as f:
            f.write(text if isinstance(text, bytes) else text.encode())
        os.chmod(path, mode)

    def read(**other):
        fields = {"file": path, "add": None, "settings": False, **call, **other}
        return reader("read", **fields)

    # What each line gives.
    write("".join(c["text"] + "\n" for c in cases["lines"]))
    code, its = read()
    want(code == 0, f"read ends with {code}: {its}")
    given = its.get("lines", [])
    want(len(given) == len(cases["lines"]), "a line is missing")
    for i, (c, x) in enumerate(zip(cases["lines"], given)):
        its = fits(x, {"number": i + 1, "taken": False, **c["gives"]})
        want(its is None, f"{c['text']}: {its}")
        want(not (x["faults"] and x["commands"]), f"{c['text']}: a fault and commands")
        words = " ".join(c["text"].split())
        whole = x["shown"] == words or x["kept"] is not None
        want((x["key"] is not None) == whole, f"{c['text']}: the key is {x['key']}")

    # A line's key is the same for the same rule in other words, and in each version.
    for c in cases["keys"]:
        write("".join(x + "\n" for x in c["lines"]))
        code, its = read()
        key = hashlib.sha256(c["form"].encode()).hexdigest()
        given_keys = [x["key"] for x in its.get("lines", [])]
        want(given_keys == [key] * len(c["lines"]), f"the key of {c['form']}: {its}")

    # The same table where the file takes settings too.
    write("daemon config module-config intents --set log.level=warn\n")
    code, its = read(settings=True)
    shown = "daemon config module-config intents --set log.level=…"
    words = ["daemon", "config", "module-config", "intents_g2", "--set=log.level=warn"]
    its = fits(
        its["lines"],
        [{"key": None, "shown": shown, "commands": [words], "faults": [], "kind": None}],
    )
    want(its is None, f"a setting: {its}")
    write("")

    # From a rule to a line.
    for c in cases["rules"]:
        code, its = reader("lines", rules=[c["rule"]], **call)
        want(code == 0, f"lines ends with {code}: {its}")
        its = fits(its["rules"][0], c["gives"])
        want(its is None, f"{c['what']}: {its}")

    # What is wrong with a call.
    deny = "policy add-rule --kind deny --action call --subject-any --contract intents_module"
    taken = [{"comment": ["taken over by Logos Test, now"], "lines": [deny]}]
    write("")
    for c in cases["wrong"]:
        fields = {"file": path, "add": None, "settings": False, **call}
        if c["call"] == "lines":
            fields = {"rules": [], **call}
        elif c["call"] == "contracts":
            fields = {"contracts": []}
        elif c["call"] == "add":
            fields = {"file": path, "digest": None, "head": [], "add": taken, **call}
        fields = {**fields, **c["with"]}
        if "table" in c["with"]:
            # What differs from the table of the cases.
            fields["table"] = {**cases["table"], **c["with"]["table"]}
        for name in c.get("without", []):
            del fields[name]
        code, its = reader(c["call"], **fields)
        want(
            code == c["code"] and c["error"] in its.get("error", ""),
            f"{c['call']} with {c['with']}: {code}, {its}",
        )
        with open(path, "rb") as f:
            want(f.read() == b"", f"{c['call']} with {c['with']} has written the file")
    # Without installed packages an option for them has one fault, also with a list.
    write("policy add-rule --kind deny --action call --subject-package a.one,b.two\n")
    code, its = read(table={**cases["table"], "modules": []})
    faults = its["lines"][0]["faults"] if code == 0 else []
    want(
        [(x["class"], x["what"]) for x in faults] == [("unknown", "a.one,b.two")]
        and "matches nothing" in faults[0]["text"],
        f"a list of packages without any: {code}, {its}",
    )
    many = {**cases["table"], "contracts": cases["table"]["contracts"][:1] * 257}
    code, its = read(table=many)
    want(code == 2 and "more than 256" in its["error"], f"many contracts: {code}, {its}")
    write("kept-rule " + "0" * 131_074 + "\n")
    code, its = read()
    fault = {"class": "form", "what": None, "text": {"part": "larger than 65536 bytes"}}
    large = {"kept": None, "shown": "kept-rule …", "faults": [fault]}
    its = fits(its["lines"], [large])
    want(its is None, f"a large kept rule: {its}")
    write(deny + "\n" + deny.replace("deny", "allow") + "\n")
    allow = [{"comment": ["taken over by x"], "lines": [deny, deny.replace("deny", "allow")]}]
    code, its = read(add=allow)
    want(
        [bool(x["faults"]) for x in its.get("lines", [])] == [False, False, False, True],
        f"an allow that is about to be added: {its}",
    )
    for text in (b"", b"[]", b'{"form":1', b'{"form":1,"x":"\xff"}', b"{" * 5000):
        code, its = reader.raw("read", text)
        want(code == 2 and "error" in its, f"read of {text[:20]!r}: {code}, {its}")
    code, its = reader.raw("read", b'"' + b"a" * 4_194_304 + b'"')
    want(code == 2 and "larger" in its["error"], f"a large input: {code}")
    code, its = reader.raw("else", b"")
    want(code == 2, f"an unknown call: {code}")

    # The file.
    if os.name == "posix":
        good = "policy add-rule --kind deny --subject-any --contract intents_module\n"
        digest = hashlib.sha256(good.encode()).hexdigest()
        write(good)
        code, its = read()
        want(code == 0 and its["digest"] == digest, f"the digest: {its['digest']}")
        for mode in (0o644, 0o620, 0o400, 0o606):
            write(good, mode)
            code, its = read()
            want(code == 3 and "chmod 600" in its["error"], f"rights {mode:o}: {code}")
        os.chmod(path, 0o600)
        for text, why in (
            (SECRET + "\n\x1b[2J\n", "line 2 holds a control character"),
            (SECRET + "\n" + "\u0085\n", "line 2 holds a control character"),
            (SECRET.encode() + b"\n\xff\n", "line 2 is not UTF-8"),
            (SECRET * 262_145, "larger than 1048576 bytes"),
        ):
            write(text)
            code, its = read()
            want(code == 3 and why in its["error"], f"{why}: {code}, {its}")
        os.remove(path)
        code, its = read()
        want(code == 0 and its["digest"] is None and its["lines"] == [], f"no file: {its}")
        other = os.path.join(base, "other")
        with open(other, "w", encoding="utf-8") as f:
            f.write(good)
        os.chmod(other, 0o600)
        os.symlink(other, path)
        code, its = read()
        want(code == 3 and "symbolic link" in its["error"], f"a link: {code}, {its}")
        os.remove(path)
        os.mkdir(path)
        code, its = read()
        want(code == 3, f"a directory in its place: {code}, {its}")
        os.rmdir(path)
        write(good)
        os.chmod(base, 0o777)
        code, its = read()
        want(code == 3 and "chmod 700" in its["error"], f"an open folder: {code}, {its}")
        os.chmod(base, 0o700)

        # Adding a block.
        # What stands in a comment stays one: no name in it can become a line.
        lines = [deny, "kept-rule " + cases["rules"][0]["rule"]]
        adding = [
            {"comment": ["taken over by Logos Test, now", "", "  a policy add-rule"], "lines": lines[:1]},
            {"comment": ["policy add-rule --subject-any"], "lines": lines[1:]},
        ]
        block = (
            f"# taken over by Logos Test, now\n#\n#   a policy add-rule\n{lines[0]}\n"
            f"# policy add-rule --subject-any\n{lines[1]}\n"
        )
        code, its = read(add=adding)
        places = [(x["number"], x["taken"]) for x in its["lines"]]
        want(
            code == 0
            and its["digest"] == digest
            and places == [(1, False), (6, True), (8, True)],
            f"a block that is about to be added: {its}",
        )
        with open(path, encoding="utf-8") as f:
            want(f.read() == good, "read has changed the file")
        add = {"file": path, "head": ["mine", ""], "add": adding, **call}
        code, its = reader("add", digest="0" * 64, **add)
        want(code == 4, f"another file: {code}, {its}")
        code, its = reader("add", digest=None, **add)
        want(code == 4, f"a file where none was: {code}, {its}")
        with open(path, encoding="utf-8") as f:
            want(f.read() == good, "a refused add has changed the file")
        code, its = reader("add", digest=digest, **add)
        with open(path, "rb") as f:
            now = f.read()
        want(
            code == 0
            and now.decode() == good + "\n" + block + "\n"
            and its["digest"] == hashlib.sha256(now).hexdigest()
            and stat.S_IMODE(os.stat(path).st_mode) == 0o600,
            f"add: {code}, {its}, {now!r}",
        )
        code, again = read()
        want(again["digest"] == its["digest"] and len(again["lines"]) == 3, "after add")
        os.remove(path)
        code, its = reader("add", digest=digest, **add)
        want(code == 4 and not os.path.exists(path), f"the file is gone: {code}, {its}")
        code, its = reader("add", digest=None, **add)
        with open(path, encoding="utf-8") as f:
            now = f.read()
        want(
            code == 0
            and now == "# mine\n#\n\n" + block + "\n"
            and stat.S_IMODE(os.stat(path).st_mode) == 0o600,
            f"a new file: {code}, {its}, {now!r}",
        )
        write("#" * 1_048_570 + "\n")
        code, its = read()
        code, its = reader("add", digest=its["digest"], **add)
        want(code == 3 and "larger" in its["error"], f"too large: {code}, {its}")
        want(os.listdir(base) != [] and len(os.listdir(base)) == 2, "a file is left behind")

    # `logosctl` takes the words, and the rule comes back as a line that gives it.
    def rules(what, command):
        policy = os.path.join(base, "policy.cbor")
        with open(policy, "wb") as f:
            f.write(
                b"\xa3\x65rules\x80\x66format\x78\x22logos-core-nim.authority-policy.v1"
                b"\x66source\x64test"
            )
        os.chmod(policy, 0o600)
        # A session of its own: without `--file` it would ask the one of whoever runs this.
        session = "--session-dir=" + os.path.join(base, "none")
        p = subprocess.run(
            [args.logosctl, session, "--json", *command, "--file=" + policy],
            capture_output=True,
            text=True,
        )
        want(p.returncode == 0, f"{what}: logosctl: {p.stdout}{p.stderr}")
        with open(policy, "rb") as f:
            its = rules_of(f.read())
        want(len(its) == 1, f"{what} gives {len(its)} rules")
        return its

    ran = 0
    for c, x in zip(cases["lines"], given) if args.logosctl else []:
        for command in x["commands"]:
            for rule in rules(c["text"], command):
                ran += 1
                code, its = reader("lines", rules=[rule.hex()], **call)
                back = its["rules"][0]["commands"]
                # Another word can say the same: `1h` and `3600000ms`.
                want(
                    back == [command]
                    or len(back) == 1
                    and rules(c["text"], back[0]) == [rule],
                    f"{c['text']} comes back as {its}, not as {command}",
                )
                if x["kind"] == "deny":
                    write("kept-rule " + rule.hex() + "\n")
                    code, its = read()
                    kept = {"kind": "deny", "kept": rule.hex(), "commands": [], "faults": []}
                    its = fits(its["lines"], [kept])
                    want(its is None, f"{c['text']} as a kept rule: {its}")
    # A line for a rule gives this rule.
    for c in cases["rules"] if args.logosctl else []:
        code, its = reader("lines", rules=[c["rule"]], **call)
        for command in its["rules"][0]["commands"]:
            ran += 1
            want(rules(c["what"], command) == [bytes.fromhex(c["rule"])], f"{c['what']}: {its}")
    want(ran > 0 or not args.logosctl, "no command was run")

    if args.contract:
        name = "a_module"
        by_file = {
            "name": name,
            "version": "",
            "root": None,
            "file": args.contract,
            "interfaces": [],
        }
        code, its = reader("contracts", contracts=[by_file])
        want(code == 0 and len(its["contracts"]) == 1, f"contracts: {code}, {its}")
        full = its["contracts"][0]
        own = {
            x: root
            for x, root in full["names"]["methods"].items()
            if root and root not in full["names"]["in_interface"]
        }
        want(len(own) > 0, f"{args.contract} has no method")
        start = "policy add-rule --kind deny --subject-any --action call --contract " + name
        write("".join(f"{start} --method {x}\n" for x in own) + start + "\n")
        both = []
        for its in ({**full, "names": None}, {**full, "file": None}):
            table = {**cases["table"], "contracts": [its]}
            code, its = read(table=table)
            want(code == 0 and len(its["lines"]) == len(own) + 1, f"{name}: {code}, {its}")
            both.append([rules(x["shown"], y) for x in its["lines"] for y in x["commands"]])
        want(both[0] == both[1], f"{args.contract} gives other rules by its names alone")
        want(len(both[0]) == len(own) + 1, f"a line of {name} gives no rule")
        ran += 2 * len(both[0])
        other = {**full, "root": "00" * 32}
        code, its = read(table={**cases["table"], "contracts": [other]})
        want(code == 2 and "another root" in its["error"], f"another root: {code}, {its}")

    if failed:
        sys.exit(f"own_rules_check: {len(failed)} of {checks} checks failed")
    print(f"own_rules_check: {checks} checks passed ({ran} rules set with logosctl)")


main()
