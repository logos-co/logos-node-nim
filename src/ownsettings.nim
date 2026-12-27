## A module's value that was set on the running node, as a line for
## `<data-dir>/config/own-changes` [IMPL-DECISION G1426].
##
## `logosctl config stage` changes a value in the Runtime alone. The Runtime takes the
## value that lcn-node provides as a whole, so the next one that differs from the last
## would take the person's keys away, and so would an upgrade that gives the module a
## new instance. What the person changed is the difference between the value that the
## instance holds and the one that the configuration gave it before.

{.push raises: [].}

import std/[algorithm, json, sequtils, strutils, tables]
import results
import logos_sdk_common/base/hex
import logos_sdk_common/cbor
import logos_sdk_common/contracts/rc_types
from logos_daemon/ctlhelpers import encodeInlineModuleConfig
from logos_daemon/ctloptions import Line, parseLine
import ./ownrules

type
  Path* = seq[string] ## a key in a value: @["log", "level"]

  Change* = object ## What a line does to one key.
    path*: Path
    what*: string ## to compare two lines, and not to be shown: it can be secret

  Live* = object ## A value that was set on the running node.
    name*: string ## what a line calls the instance
    declaration*: seq[byte] ## of its configuration
    value*: seq[byte]
    base*: Opt[seq[byte]]
      ## what the configuration gave the instance before; none: it is not known
    next*: seq[byte] ## what the next configuration gives it, the file's lines included
    before*, now*: seq[Change]
      ## the file's lines for the instance: when `base` was set, and now

  Carried* = object
    line*: string ## for the file; empty: there is nothing to write
    keys*: seq[Path] ## what it is about
    older*: seq[Path]
      ## changed on the node, and in the file since: the file's line is the newer one
    fault*: string

func isRecord(v: CborValue): bool =
  v.kind == ckMap and v.entries.allIt(it[0].kind == ckText)

proc at(v: CborValue, path: Path): Opt[CborValue] =
  var here = v
  for part in path:
    if here.kind != ckMap:
      return
    here = here.lookup(part).valueOr:
      return
  Opt.some(here)

proc same(a, b: Opt[CborValue]): bool =
  a.isSome == b.isSome and (a.isNone or encodeCbor(a.get) == encodeCbor(b.get))

proc differing*(a, b: CborValue): seq[Path] =
  ## The keys in which two values differ, each as deep as both have a map there.
  if encodeCbor(a) == encodeCbor(b):
    return
  if not a.isRecord or not b.isRecord:
    return @[newSeq[string]()]
  var keys: seq[string]
  for (k, _) in a.entries & b.entries:
    if k.text notin keys:
      keys.add(k.text)
  for k in keys.sorted:
    let (x, y) = (a.lookup(k), b.lookup(k))
    if x.isSome and y.isSome:
      for p in differing(x.get, y.get):
        result.add(@[k] & p)
    else:
      result.add(@[k])

func touches(a, b: Path): bool =
  ## One is the other or stands in it.
  let n = min(a.len, b.len)
  a[0 ..< n] == b[0 ..< n]

# A value's text -----------------------------------------------------------------------

proc quoted(s: string): string =
  ## JSON for a line of the file: words are split at blanks, `ownrules` refuses control
  ## characters, and takes a word with `'` at an end for one that a shell should read.
  result = "\""
  var i = 0
  while i < s.len:
    let c = s[i]
    if c == '\xc2' and i < s.high and s[i + 1] in {'\x80' .. '\x9f'}:
      inc i
      result.add("\\u00" & toHex(ord(s[i]), 2).toLowerAscii)
    elif c in {'\0' .. ' ', '\x7f', '\''}:
      result.add("\\u00" & toHex(ord(c), 2).toLowerAscii)
    elif c in {'"', '\\'}:
      result.add("\\" & c)
    else:
      result.add(c)
    inc i
  result.add("\"")

func plain(part: string): bool =
  ## It can stand in a key after `--set`.
  part.len > 0 and part[0] != '-' and part.allCharsInSet(Letters + Digits + {'_', '-'})

proc shown*(path: Path): string =
  ## `log.level`; what is no plain name stands in quotes, with its controls written out.
  path
    .mapIt(
      if it.plain:
        it
      else:
        quoted(it)
    )
    .join(".")

proc shown*(paths: openArray[Path]): string =
  paths.mapIt(it.shown).join(", ")

proc jsonOf(v: CborValue): Result[string, string] =
  ## Without blanks. `encodeInlineModuleConfig` reads what this writes.
  case v.kind
  of ckText:
    ok(quoted(v.text))
  of ckUint, ckNint:
    ok(toDiag(v))
  of ckSimple:
    let word = toDiag(v)
    if word in ["true", "false"]:
      ok(word)
    else:
      err("a line has no form for it")
  of ckArray:
    var items: seq[string]
    for x in v.items:
      items.add(?jsonOf(x))
    ok("[" & items.join(",") & "]")
  of ckMap:
    if not v.isRecord:
      return err("it has a key that is no text")
    var entries: seq[string]
    for (k, x) in v.entries:
      entries.add(quoted(k.text) & ":" & ?jsonOf(x))
    ok("{" & entries.join(",") & "}")
  of ckBytes:
    err("it has bytes inside a list or a map")
  else:
    err("a line has no form for it")

proc setText(v: CborValue): Result[string, string] =
  ## What stands after `KEY=`: `encodeInlineModuleConfig` reads a word as a text when
  ## nothing else fits.
  if v.kind == ckBytes:
    return ok("hex:" & toHex(v.bytes))
  if v.kind == ckText:
    let s = v.text
    let bare =
      s.len > 0 and s.allCharsInSet(Letters + Digits + {'_', '-', '.', '/', ':', '@'}) and
      s notin ["true", "false"] and not s.startsWith("hex:") and
      not s.allCharsInSet(Digits + {'-'})
    if bare:
      return ok(s)
  jsonOf(v)

proc lineFor(
    name: string, value: CborValue, paths: openArray[Path]
): Result[string, string] =
  ## A line that gives each key of `paths` what `value` has there. One line, since the
  ## keys of a value can depend on each other.
  var unset, sets: seq[string]
  for path in paths:
    if path.len == 0:
      return err("the value is no map")
    template orWhy(r: Result[string, string]): string =
      r.valueOr:
        return err(path.shown & ": " & error)

    if not path.all(plain):
      # No schema has such a name [SPEC INTERFACE §1.3].
      return err(path.shown & ": a key after --set is letters, digits, _ and -")
    let v = value.at(path)
    if v.isNone:
      unset.add("--unset " & path.join("."))
    else:
      sets.add("--set " & path.join(".") & "=" & orWhy(setText(v.get)))
  ok((@[ModuleConfig, name] & unset & sets).join(" "))

# Lines --------------------------------------------------------------------------------

proc leaves(at: Path, j: JsonNode, into: var seq[Change]) =
  if j.kind == JObject and j.len > 0:
    for k, v in j:
      leaves(at & @[k], v, into)
  else:
    into.add(Change(path: at, what: $j))

proc changesOf*(command: seq[string]): seq[Change] =
  ## What a setting's command does, key by key.
  let line = parseLine(command).valueOr:
    return
  for x in line.opts.getOrDefault("unset"):
    result.add(Change(path: x.split('.'), what: "unset"))
  for x in line.opts.getOrDefault("patch-json"):
    try:
      leaves(@[], parseJson(x), result)
    except CatchableError:
      discard
  for x in line.opts.getOrDefault("set"):
    let eq = x.find('=')
    if eq > 0:
      result.add(Change(path: x[0 ..< eq].split('.'), what: x[eq .. ^1]))

proc settingApplied*(
    declaration: seq[byte], value: Opt[seq[byte]], command: seq[string]
): Result[seq[byte], string] =
  ## `value` with a setting's command run on it, by the function that `logosctl` calls
  ## for it. A value can be secret, and each user of the machine can read the
  ## arguments of a program that runs.
  let line = ?parseLine(command)
  let its = ?LogosNSModuleConfigurationConfigurationDeclaration.decode(declaration)
  let patch = line.opts.getOrDefault("patch-json")
  encodeInlineModuleConfig(
    its.schema.document,
    its.schema.root,
    value,
    Opt.none(string),
    if patch.len > 0:
      Opt.some(patch[^1])
    else:
      Opt.none(string),
    line.opts.getOrDefault("set"),
    line.opts.getOrDefault("unset"),
  )

proc unheard*(x: Live): seq[Path] =
  ## `x.next` is what the instance was given before, so the Runtime keeps what was set on
  ## the node. The keys of it that lines of the file have named, or no longer name, since
  ## then: the person can take the file's word for the later one.
  let (value, next) = (decodeCbor(x.value), decodeCbor(x.next))
  if value.isOk and next.isOk:
    for path in differing(next.get, value.get):
      if x.now.filterIt(it.path.touches(path)) !=
          x.before.filterIt(it.path.touches(path)):
        result.add(path)

proc wayOut(name: string): string =
  ## A line of the file decides its keys, so nothing has to be carried for them.
  "\nWrite the values that you want for them as a line into config/" & OwnChangesName &
    ": " & ModuleConfig & " " & name &
    " --set KEY=VALUE, or --patch-json for what --set cannot say"

proc carried*(x: Live): Carried =
  ## What of `x.value` the next configuration would take away, as a line. The line
  ## stands after the file's own, so it holds.
  template decoded(bytes: seq[byte], what: string): CborValue =
    decodeCbor(bytes).valueOr:
      return Carried(fault: "the value that " & what & " does not decode: " & error.msg)

  let value = decoded(x.value, x.name & " holds")
  let next = decoded(x.next, "this build gives " & x.name)
  let differ = differing(next, value)
  if differ.len == 0:
    return
  proc changes(its: seq[Change], path: Path): seq[Change] =
    its.filterIt(it.path.touches(path))

  if x.base.isNone:
    # Which keys the person changed, and which the build, cannot be told. A line in the
    # file is the person's word on a key.
    let open = differ.filterIt(x.now.changes(it).len == 0)
    if open.len > 0:
      result.fault =
        x.name & " holds other values than this build gives it, and lcn-node cannot " &
        "tell which of them were set on the running node: " & open.shown & wayOut(
          x.name
        )
    else:
      result.older = differ
    return
  let base = decoded(x.base.get, "the configuration gave " & x.name)
  let changed = differing(base, value)
  for path in changed:
    if same(next.at(path), value.at(path)):
      continue
    if x.now.changes(path) != x.before.changes(path):
      result.older.add(path)
    else:
      result.keys.add(path)
  if result.keys.len == 0:
    return
  let line = lineFor(x.name, value, result.keys)
  # The line is tried where the person made the change: it has to give what the
  # instance holds, but for what the file's own lines decide.
  let tried =
    if line.isErr:
      Result[seq[byte], string].err(line.error)
    else:
      settingApplied(x.declaration, x.base, line.get.splitWhitespace)
  let gives =
    if tried.isErr:
      Result[CborValue, string].err(tried.error)
    else:
      decodeCbor(tried.get).mapErr(
        proc(e: auto): string =
          e.msg
      )
  if gives.isErr or differing(gives.get, value) != changed.filterIt(
    it notin result.keys
  ):
    result.fault =
      "what was set on the running node for " & x.name & " has no form as a line: " &
      result.keys.shown & (if line.isErr: " (" & line.error & ")" else: "") &
      wayOut(x.name)
    return
  result.line = line.get
