## lcn-node: one-command 7-module Logos Core node launcher (L3).
##
##   lcn-node [run]     configure a data directory if it is new, start logosd with
##                      storage, lez_rln, rln, membership_alloc, delivery, blockchain,
##                      and openmetrics, wait until all 7 are ready (and delivery
##                      reaches node_state "running"), and stay in the foreground
##                      until Ctrl+C, SIGTERM, or SIGHUP
##   lcn-node upgrade   cleanly stop logosd, replace any modules whose artifact or
##                      contract facts changed via `state_transfers` (mode: "move"),
##                      verify all 7 instances start ready with state preserved, and
##                      update lcn-node.json without resetting the node
##   lcn-node stop      the same stop, for a node whose launcher is gone
##   lcn-node ctl …     logosctl on the node's session
##   lcn-node changes   what the operator's own rules and settings, in
##                      config/own-changes, give at the next start
##   lcn-node reset     remove what lcn-node made in the data directory
##
## Shutdown uses W3-S orchestration preparations (`storage`, `delivery`, and
## `openmetrics` stop/start configured in `daemon-config.cbor`), so `daemon stop --wait`
## and `SIGTERM` prepare all three cleanly without manual CLI stop calls.

import
  std/[
    algorithm, json, monotimes, nativesockets, net, os, posix, sequtils, sets, strutils,
    tables, times,
  ]
import results
import logos_sdk_common/base/hex
import logos_sdk_common/cbor
import logos_sdk_common/contracts/rc_types
import logos_core/durable
from logos_core/permissions import HostAmbient, HostAmbientConstraints
import logos_daemon/daemon_config_types
from logos_daemon/ctlhelpers import canonicalPolicyCbor
from logos_daemon/config import nil
from logos_daemon/ctloptions import GlobalOptions, Line, parseLine
from logos_daemon/interfacenotes import interfaceNotes
from logos_daemon/operatorrules import SettingsMethod, policyChange, refusal
import ./[nodelib, ownchanges, ownsettings]

const
  JsonMarker = "lcn-node.json"
  CreatingMarker = "lcn-node.creating"
  LockFile = "lcn-node.lock"
  ReplacedDir = "replaced"
  OwnDirs = ["session", "config", "logs", "keygen"]
  JsonFormat = 3
  DefaultStartupTimeoutS = 300
  StatusTimeoutMs = 60_000
  # W3-S stop bounds: preparation phase (20 s) + shutdown grace (20 s) + margin.
  DaemonStopMs = PrepareGraceMs + ShutdownGraceMs + 5_000
  LogosdExitMs = PrepareGraceMs + 2 * ShutdownGraceMs + 5_000 + 10_000
  KillWaitMs = 5_000
  SocketWaitMs = 10_000 # for the control socket of a logosd that this launcher did not start
  HostWaitMs = 10_000
  ModuleHostName = "logos-module-host"
  KeystoreTimeoutMs = 180_000
  KeptLogs = 3
  EndpointTail = len("/run/ep/") + 8 + len("/logos_.sock")

  FingerprintNames = [
    ("storage_library_blake3", "the storage library's BLAKE3-256"),
    ("lez_rln_library_blake3", "the lez_rln library's BLAKE3-256"),
    ("rln_library_blake3", "the rln library's BLAKE3-256"),
    ("membership_alloc_library_blake3", "the membership_alloc library's BLAKE3-256"),
    ("delivery_library_blake3", "the delivery library's BLAKE3-256"),
    ("blockchain_library_blake3", "the blockchain library's BLAKE3-256"),
    ("openmetrics_library_blake3", "the openmetrics library's BLAKE3-256"),
    ("storage_primary_root", "storage's primary contract root"),
    ("lcn_storage_fetch_root", "lcn.storage_fetch's root"),
    ("lcn_metrics_source_root", "lcn.metrics_source's root"),
    ("lez_rln_primary_root", "lez_rln's primary contract root"),
    ("rln_primary_root", "rln's primary contract root"),
    ("membership_alloc_primary_root", "membership_alloc's primary contract root"),
    ("delivery_primary_root", "delivery's primary contract root"),
    ("blockchain_v4_root", "blockchain's v4 contract root"),
    ("blockchain_v3_root", "blockchain's v3 contract root"),
    ("blockchain_v2_root", "blockchain's v2 contract root"),
    ("blockchain_v1_root", "blockchain's v1 contract root"),
    ("openmetrics_primary_root", "openmetrics's primary contract root"),
    ("storage_declaration_blake3", "storage's configuration declaration (BLAKE3-256)"),
    ("lez_rln_declaration_blake3", "lez_rln's configuration declaration (BLAKE3-256)"),
    ("rln_declaration_blake3", "rln's configuration declaration (BLAKE3-256)"),
    (
      "membership_alloc_declaration_blake3",
      "membership_alloc's configuration declaration (BLAKE3-256)",
    ),
    ("delivery_declaration_blake3", "delivery's configuration declaration (BLAKE3-256)"),
    (
      "blockchain_declaration_blake3",
      "blockchain's configuration declaration (BLAKE3-256)",
    ),
    (
      "openmetrics_declaration_blake3",
      "openmetrics's configuration declaration (BLAKE3-256)",
    ),
    ("storage_entry_blake3", "the storage instance's module entry (BLAKE3-256)"),
    ("lez_rln_entry_blake3", "the lez_rln instance's module entry (BLAKE3-256)"),
    ("rln_entry_blake3", "the rln instance's module entry (BLAKE3-256)"),
    (
      "membership_alloc_entry_blake3",
      "the membership_alloc instance's module entry (BLAKE3-256)",
    ),
    ("delivery_entry_blake3", "the delivery instance's module entry (BLAKE3-256)"),
    ("blockchain_entry_blake3", "the blockchain instance's module entry (BLAKE3-256)"),
    ("openmetrics_entry_blake3", "the openmetrics instance's module entry (BLAKE3-256)"),
    ("permissions_blake3", "the permissions section (BLAKE3-256)"),
  ]
  EntryNames = [
    "storage_entry_blake3",
    "lez_rln_entry_blake3",
    "rln_entry_blake3",
    "membership_alloc_entry_blake3",
    "delivery_entry_blake3",
    "blockchain_entry_blake3",
    "openmetrics_entry_blake3",
  ]
  PathNames = [
    ("module_host", "the Module Host"),
    ("storage_library", "the storage library"),
    ("lez_rln_library", "the lez_rln library"),
    ("rln_library", "the rln library"),
    ("membership_alloc_library", "the membership_alloc library"),
    ("delivery_library", "the delivery library"),
    ("blockchain_library", "the blockchain library"),
    ("openmetrics_library", "the openmetrics library"),
    ("blockchain_deployment", "blockchain's deployment file"),
  ]
  Usage =
    """usage: lcn-node [--data-dir DIR] [--network devnet|testnet-0.4] [run]
                [--startup-timeout SECONDS] [--blockchain-port PORT]
                [--blend-port PORT] [--metrics-port PORT] [--genesis FILE]
       lcn-node [--data-dir DIR] [--network devnet|testnet-0.4] upgrade
                [--startup-timeout SECONDS]
       lcn-node [--data-dir DIR] [--network devnet|testnet-0.4] stop
       lcn-node [--data-dir DIR] [--network devnet|testnet-0.4] ctl LOGOSCTL-ARGS...
       lcn-node [--data-dir DIR] [--network devnet|testnet-0.4] changes
       lcn-node [--data-dir DIR] [--network devnet|testnet-0.4] reset [--yes]

run (the default): the first run in a new or empty data directory configures a
  7-module Logos Core node (storage, lez_rln, rln, membership_alloc, delivery,
  blockchain, and openmetrics); every run starts logosd, waits until all 7 are
  ready (and delivery reaches node_state "running", --startup-timeout default
  300 s), and stays in the foreground. Ctrl+C, SIGTERM, or SIGHUP runs
  `daemon stop --wait` (with W3-S preparations for storage, delivery, and
  openmetrics). A second Ctrl+C sends logosd SIGTERM, a third SIGKILL.
  --network devnet (default): loopback-only offline standalone devnet with
    ephemeral free ports.
  --network testnet-0.4: Testnet v0.4 profile (blockchain 3000/udp, blend
    3400/udp, delivery 9000/udp & 30303/tcp+udp, openmetrics 127.0.0.1:9464).
  --blockchain-port, --blend-port, --metrics-port, and --genesis fix first-run
    choices and are kept in lcn-node.json.
upgrade: cleanly stops logosd (if running), identifies any module whose pinned
  artifact or contract facts changed compared to the current build, migrates its
  persistent state to a new generation instance via daemon-config `state_transfers`
  (mode: "move"), restarts logosd to apply and verify all 7 instances reach
  ready, and updates lcn-node.json without resetting keys or state.
stop: the same stop, for a node whose launcher is gone.
ctl: logosctl --session-dir <data>/session LOGOSCTL-ARGS... In `policy add-rule` and
  `daemon config module-config` it reads the names as config/own-changes does.
changes: checks config/own-changes without a start, also while the node runs, and
  says what each line gives. Exit status 1: a line is at fault.
reset: removes what lcn-node made in the data directory (the node's chain, all
  module state and config/own-changes with it), after you type "reset" (--yes:
  without asking).

Your own rules and settings belong in <data>/config/own-changes, one logosctl
command for each line (the file says how). The configuration is lcn-node's: every
start and every upgrade sets its own again and runs those lines on it. A line that
names something this build does not have stops the start. A deny rule that was added
to the running node is written into the file at the next start. Anything else that
was changed by hand is replaced: lcn-node says so, and keeps the configuration in
config/replaced/.

One data directory, one build: a directory made by another build of the
libraries, contracts or configuration declarations is refused on `run`; run
`lcn-node upgrade` to migrate persistent state in place, run the build that made
it, or reset it with `lcn-node reset`.

The data directory: --data-dir, else LCN_NODE_DATA_DIR, else
$XDG_DATA_HOME/lcn-node (or lcn-node-testnet-0.4 for --network testnet-0.4),
else ~/.local/share/lcn-node (or lcn-node-testnet-0.4)."""

# Output -------------------------------------------------------------------------------

proc say(text: string) =
  try:
    stdout.writeLine(text)
    stdout.flushFile()
  except IOError:
    discard

proc warn(text: string) =
  try:
    stderr.writeLine("lcn-node: " & text)
  except IOError:
    discard

proc toStr(b: openArray[byte]): string =
  result = newString(b.len)
  if b.len > 0:
    copyMem(addr result[0], unsafeAddr b[0], b.len)

proc ms(d: Duration): int64 =
  d.inMilliseconds

proc elapsed(t0: MonoTime): string =
  $((getMonoTime() - t0).inSeconds) & " s"

proc secs(t0: MonoTime): string =
  formatFloat(float((getMonoTime() - t0).ms) / 1000.0, ffDecimal, 1) & " s"

# Signals ------------------------------------------------------------------------------

var
  signalCount {.volatile.}: cint
  firstSignal {.volatile.}: cint
  hangups {.volatile.}: cint

proc onSignal(sig: cint) {.noconv.} =
  if signalCount == 0:
    firstSignal = sig
  signalCount = signalCount + 1

proc onHangup(sig: cint) {.noconv.} =
  hangups = hangups + 1
  if signalCount == 0:
    firstSignal = sig
    signalCount = 1

proc installSignals() =
  var sa: Sigaction
  sa.sa_handler = onSignal
  discard sigemptyset(sa.sa_mask)
  sa.sa_flags = 0
  for s in [SIGINT, SIGTERM]:
    discard sigaction(s, sa, nil)
  var hup: Sigaction
  hup.sa_handler = onHangup
  discard sigemptyset(hup.sa_mask)
  hup.sa_flags = 0
  discard sigaction(SIGHUP, hup, nil)
  var ign: Sigaction
  ign.sa_handler = SIG_IGN
  discard sigemptyset(ign.sa_mask)
  discard sigaction(SIGPIPE, ign, nil)

proc signals(): int =
  int(signalCount)

proc signalName(sig: cint): string =
  if sig == SIGINT: "SIGINT"
  elif sig == SIGTERM: "SIGTERM"
  elif sig == SIGHUP: "SIGHUP"
  elif sig == SIGKILL: "SIGKILL"
  else: "signal " & $sig

proc interruptedStatus(): int =
  128 + int(firstSignal)

proc cExit(code: cint) {.importc: "exit", header: "<stdlib.h>", noreturn.}

proc finish(code: int) {.noreturn.} =
  try:
    stdout.flushFile()
    stderr.flushFile()
  except IOError:
    discard
  cExit(cint(code))

# Children: each in its own process group, stdin from /dev/null ------------------------

type
  Spawned = object
    pid: Pid
    outFd, errFd: cint

  Outcome = object
    code: int
    signal: cint ## the signal that ended it, else 0
    output, errors: string
    aborted: bool
    timedOut: bool

proc exitCodeOf(status: cint): int =
  if WIFEXITED(status):
    int(WEXITSTATUS(status))
  elif WIFSIGNALED(status):
    128 + int(WTERMSIG(status))
  else:
    1

proc describeStatus(status: cint): string =
  if WIFEXITED(status):
    "exited with status " & $WEXITSTATUS(status)
  elif WIFSIGNALED(status):
    "was ended by " & signalName(WTERMSIG(status))
  else:
    "ended (wait status " & $status & ")"

proc spawnChild(
    argv: seq[string],
    outPath = "",
    errPath = "",
    env: openArray[(string, string)] = [],
): Spawned =
  var fa: Tposix_spawn_file_actions
  var attr: Tposix_spawnattr
  discard posix_spawn_file_actions_init(fa)
  discard posix_spawnattr_init(attr)
  discard posix_spawn_file_actions_addopen(fa, 0, "/dev/null", O_RDONLY, Mode(0))
  var pipes: array[2, array[2, cint]]
  result.outFd = -1
  result.errFd = -1
  for i, path in [outPath, errPath]:
    let target = cint(i + 1)
    if path.len == 0:
      if pipe(pipes[i]) != 0:
        die("cannot make a pipe: " & $strerror(errno))
      for fd in pipes[i]:
        discard fcntl(fd, F_SETFD, FD_CLOEXEC)
      discard posix_spawn_file_actions_adddup2(fa, pipes[i][1], target)
    else:
      discard posix_spawn_file_actions_addopen(
        fa, target, cstring(path), O_WRONLY or O_CREAT or O_APPEND, Mode(0o600)
      )
  discard posix_spawnattr_setpgroup(attr, 0)
  var mask, defaults: Sigset
  discard sigemptyset(mask)
  discard sigemptyset(defaults)
  for s in [SIGINT, SIGTERM, SIGHUP, SIGPIPE, SIGQUIT]:
    discard sigaddset(defaults, s)
  discard posix_spawnattr_setsigmask(attr, mask)
  discard posix_spawnattr_setsigdefault(attr, defaults)
  discard posix_spawnattr_setflags(
    attr, POSIX_SPAWN_SETPGROUP or POSIX_SPAWN_SETSIGMASK or POSIX_SPAWN_SETSIGDEF
  )
  var envList: seq[string]
  for k, v in envPairs():
    var replaced = false
    for (ek, _) in env:
      if ek == k:
        replaced = true
    if not replaced:
      envList.add(k & "=" & v)
  for (k, v) in env:
    envList.add(k & "=" & v)
  let cargv = allocCStringArray(argv)
  let cenv = allocCStringArray(envList)
  var pid: Pid
  let rc = posix_spawn(pid, cstring(argv[0]), fa, attr, cargv, cenv)
  deallocCStringArray(cargv)
  deallocCStringArray(cenv)
  discard posix_spawn_file_actions_destroy(fa)
  discard posix_spawnattr_destroy(attr)
  for i, path in [outPath, errPath]:
    if path.len == 0:
      discard posix.close(pipes[i][1])
  if rc != 0:
    for i, path in [outPath, errPath]:
      if path.len == 0:
        discard posix.close(pipes[i][0])
    die("cannot start " & argv[0] & ": " & $strerror(rc))
  result.pid = pid
  if outPath.len == 0:
    result.outFd = pipes[0][0]
  if errPath.len == 0:
    result.errFd = pipes[1][0]

proc await(s: Spawned, timeoutMs: int, abortAt = 0): Outcome =
  var fds = [s.outFd, s.errFd]
  var bufs: array[2, string]
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  var termSent, killSent, exited = false
  var termAt, drainUntil: MonoTime
  var status: cint
  var buf = newString(65536)
  while true:
    var pfds: seq[TPollfd]
    for fd in fds:
      if fd >= 0:
        pfds.add(TPollfd(fd: fd, events: POLLIN))
    if pfds.len > 0:
      if poll(addr pfds[0], Tnfds(pfds.len), 100) > 0:
        for p in pfds:
          if p.revents != 0:
            let i = (if p.fd == fds[0]: 0 else: 1)
            let r = posix.read(p.fd, addr buf[0], buf.len)
            if r > 0:
              bufs[i].add(buf[0 ..< r])
            elif r == 0 or (errno != EINTR and errno != EAGAIN):
              discard posix.close(p.fd)
              fds[i] = -1
    else:
      os.sleep(50)
    if not exited:
      let w = waitpid(s.pid, status, WNOHANG)
      if w == s.pid or (w < 0 and errno == ECHILD):
        exited = true
        drainUntil = getMonoTime() + initDuration(milliseconds = 500)
    if exited:
      if (fds[0] < 0 and fds[1] < 0) or getMonoTime() > drainUntil:
        break
      continue
    let now = getMonoTime()
    if not termSent:
      if abortAt > 0 and signals() >= abortAt:
        result.aborted = true
      elif now > deadline:
        result.timedOut = true
      if result.aborted or result.timedOut:
        discard kill(-s.pid, SIGTERM)
        termSent = true
        termAt = now
    elif not killSent and (now - termAt).ms > 2000:
      discard kill(-s.pid, SIGKILL)
      killSent = true
  for fd in fds:
    if fd >= 0:
      discard posix.close(fd)
  result.output = bufs[0]
  result.errors = bufs[1]
  result.code = exitCodeOf(status)
  if WIFSIGNALED(status):
    result.signal = WTERMSIG(status)

proc why(o: Outcome): string =
  if o.timedOut:
    return "no answer in time"
  if o.aborted:
    return "interrupted"
  try:
    let j = parseJson(o.output)
    for key in ["message", "error"]:
      if j.hasKey(key) and j[key].kind == JString:
        return j[key].getStr
  except CatchableError:
    discard
  var text = (o.errors.strip & "\n" & o.output.strip).strip
  if text.len > 600:
    text = "…" & text[^600 ..^ 1]
  if text.len == 0: "exit status " & $o.code else: text

proc text(j: JsonNode): string =
  if j.isNil: "" else: $j

proc reply(o: Outcome): JsonNode =
  try:
    parseJson(o.output)
  except CatchableError:
    newJNull()

# Build & Node -------------------------------------------------------------------------

type
  Build = object
    logosd, logosctl, keygen: string
    paths: NodePaths
    blockchainStandaloneCfg: string

  Opts = object
    dataDir: string
    network: NetworkProfile
    networkGiven: bool
    startupTimeoutS: int
    port, blendPort, metricsPort: int
    genesis: string
    yes: bool
    cmd: string
    rest: seq[string]
    given: seq[string]

  Node = object
    dir, session: string
    dirArg: string
    build: Build

  Logosd = object
    pid: Pid
    own: bool
    answered: bool ## it has answered a control command, so its socket was open
    ended: bool
    status: cint
    probedAt: MonoTime

var previousLogosd = ""

proc envPath(name: string, dir = false): string =
  result = getEnv(name)
  if result.len == 0:
    die(name & " is not set: run lcn-node from its package (its bin/lcn-node sets it)")
  if not (if dir: dirExists(result) else: fileExists(result)):
    die(name & ": " & result & " does not exist")

proc buildFromEnv(): Build =
  Build(
    logosd: envPath("LCN_NODE_LOGOSD"),
    logosctl: envPath("LCN_NODE_LOGOSCTL"),
    keygen: envPath("LCN_NODE_KEYGEN"),
    paths: NodePaths(
      moduleHost: envPath("LCN_NODE_MODULE_HOST"),
      storagePackage: envPath("LCN_NODE_STORAGE_MODULE", dir = true),
      lezRlnPackage: envPath("LCN_NODE_LEZ_RLN_MODULE", dir = true),
      rlnPackage: envPath("LCN_NODE_RLN_MODULE", dir = true),
      membershipAllocPackage: envPath("LCN_NODE_MEMBERSHIP_ALLOC_MODULE", dir = true),
      deliveryPackage: envPath("LCN_NODE_DELIVERY_MODULE", dir = true),
      blockchainPackage: envPath("LCN_NODE_BLOCKCHAIN_MODULE", dir = true),
      openmetricsPackage: envPath("LCN_NODE_OPENMETRICS_MODULE", dir = true),
      blockchainDeployment: envPath("LCN_NODE_BLOCKCHAIN_DEPLOYMENT"),
      storageFetchCddl: envPath("LCN_NODE_STORAGE_FETCH_CDDL"),
      metricsSourceCddl: envPath("LCN_NODE_METRICS_SOURCE_CDDL"),
    ),
    blockchainStandaloneCfg: envPath("LCN_NODE_BLOCKCHAIN_STANDALONE_CFG"),
  )

proc defaultDataDir(network = npDevnet): string =
  let leaf =
    case network
    of npDevnet: "lcn-node"
    of npTestnet04: "lcn-node-testnet-0.4"
  let xdg = getEnv("XDG_DATA_HOME")
  if xdg.len > 0 and xdg.isAbsolute:
    return xdg / leaf
  let home = getEnv("HOME")
  if home.len == 0:
    die("no data directory: set --data-dir, LCN_NODE_DATA_DIR or HOME")
  home / ".local" / "share" / leaf

proc normal(path: string): string =
  try:
    absolutePath(path).normalizedPath
  except CatchableError as e:
    die(path & " cannot be resolved: " & e.msg)

proc resolveNode(o: Opts, needBuild = true): Node =
  var d = o.dataDir
  if d.len == 0:
    d = getEnv("LCN_NODE_DATA_DIR")
  let explicit = d.len > 0
  if d.len == 0:
    d = defaultDataDir(o.network)
  result.dir = normal(d)
  result.session = normal(result.dir / "session")
  if explicit and result.dir != normal(defaultDataDir(o.network)):
    result.dirArg = " --data-dir " & quoteShell(result.dir)
  elif o.network != npDevnet:
    result.dirArg = " --network " & networkName(o.network)
  if needBuild:
    result.build = buildFromEnv()

proc ctl(
    n: Node,
    args: openArray[string],
    timeoutMs: int,
    abortAt = 0,
    mode = "--json",
    limitMs = 0,
    session = "",
): Outcome =
  var argv =
    @[n.build.logosctl, "--session-dir", (if session.len > 0: session else: n.session)]
  if mode.len > 0:
    argv.add(mode)
  argv.add(["--timeout", $timeoutMs])
  argv.add(args)
  await(spawnChild(argv), (if limitMs > 0: limitMs else: timeoutMs + 2000), abortAt)

proc instancesList(names: InstanceNames): seq[(string, string)] =
  @[
    (StorageModule, names.storage),
    (LezRlnModule, names.lezRln),
    (RlnModule, names.rln),
    (MembershipAllocModule, names.membershipAlloc),
    (DeliveryModule, names.delivery),
    (BlockchainModule, names.blockchain),
    (OpenmetricsModule, names.openmetrics),
  ]

# Session path length [DAEMON.md §2; G58] ----------------------------------------------

{.emit: """/*TYPESECTION*/
#include <sys/un.h>
static int lcnNodeSunPathBytes(void) {
  return (int)sizeof(((struct sockaddr_un *)0)->sun_path);
}
""".}

proc lcnNodeSunPathBytes(): cint {.importc, nodecl.}

proc checkSessionPath(n: Node) =
  let limit = int(lcnNodeSunPathBytes()) - 1 - EndpointTail
  if n.session.len > limit:
    die(
      "the session path " & n.session & " is " & $n.session.len & " bytes; logosd allows " &
        "at most " & $limit & " here, so that its endpoints fit a unix socket address " &
        "(DAEMON.md §2). Name a shorter --data-dir."
    )

# Machine checks [G116; F9] ------------------------------------------------------------

proc checkAdx() =
  when defined(linux) and defined(amd64):
    var flags: seq[string]
    try:
      for line in lines("/proc/cpuinfo"):
        if line.startsWith("flags"):
          flags = line.splitWhitespace
          break
    except CatchableError as e:
      die("/proc/cpuinfo cannot be read: " & e.msg)
    if "adx" notin flags:
      die(
        "this CPU has no ADX, which the blockchain node needs on x86_64 (G116); " &
          "it would end with SIGILL"
      )

proc portTaken(port: uint16, host = LoopbackHost, checkTcp = true, checkUdp = true): bool =
  var pairs: seq[(SockType, Protocol)] = @[]
  if checkUdp:
    pairs.add((SockType.SOCK_DGRAM, Protocol.IPPROTO_UDP))
  if checkTcp:
    pairs.add((SockType.SOCK_STREAM, Protocol.IPPROTO_TCP))
  for (typ, proto) in pairs:
    var s: Socket
    try:
      s = newSocket(Domain.AF_INET, typ, proto)
    except CatchableError:
      return true
    try:
      if typ == SockType.SOCK_STREAM:
        s.setSockOpt(OptReuseAddr, true)
      s.bindAddr(Port(port), host)
    except CatchableError:
      s.close()
      return true
    s.close()
  false

proc checkPorts(
    port, blendPort, metricsPort: uint16, network = npDevnet
) =
  let bcHost =
    case network
    of npDevnet: LoopbackHost
    of npTestnet04: WildcardHost
  for (name, p) in [("swarm", port), ("blend", blendPort)]:
    if portTaken(p, host = bcHost, checkTcp = (network == npDevnet), checkUdp = true):
      die(
        "blockchain's " & name & " port " & $p & " on " & bcHost & " is taken; this data " &
          "directory keeps it (a first-run choice). Free it, or reset the directory."
      )
  if portTaken(metricsPort, host = LoopbackHost, checkTcp = true, checkUdp = false):
    die(
      "openmetrics port " & $metricsPort & " on 127.0.0.1 is taken; this data " &
        "directory keeps it (a first-run choice). Free it, or reset the directory."
    )

# Locks --------------------------------------------------------------------------------

var
  LOCK_EX {.importc, header: "<sys/file.h>".}: cint
  LOCK_NB {.importc, header: "<sys/file.h>".}: cint

proc flock(fd: cint, op: cint): cint {.importc, header: "<sys/file.h>".}

proc lockLauncher(dir: string): Result[cint, string] =
  let path = dir / LockFile
  for attempt in 0 .. 2:
    let fd = posix.open(cstring(path), O_RDWR or O_CREAT or O_CLOEXEC, Mode(0o600))
    if fd < 0:
      return err("cannot open " & path & ": " & $strerror(errno))
    if flock(fd, LOCK_EX or LOCK_NB) != 0:
      let e = errno
      discard posix.close(fd)
      if e == EWOULDBLOCK or e == EAGAIN:
        var pid = ""
        try:
          pid = readFile(path).strip
        except CatchableError:
          discard
        return err(
          "another lcn-node" & (if pid.len > 0: " (pid " & pid & ")" else: "") & " runs on " &
            dir
        )
      return err("cannot lock " & path & ": " & $strerror(e))
    var held, there: Stat
    if fstat(fd, held) == 0 and stat(cstring(path), there) == 0 and
        held.st_dev == there.st_dev and held.st_ino == there.st_ino:
      discard ftruncate(fd, 0)
      let me = $getpid() & "\n"
      discard posix.write(fd, cstring(me), me.len)
      return ok(fd)
    discard posix.close(fd)
  err(path & " was replaced while lcn-node locked it; run it again")

proc sessionHeld(session: string): bool =
  if not dirExists(session):
    return false
  var l = acquire(session)
  if l.isErr:
    if "in use" in l.error:
      return true
    die("the session " & session & " cannot be checked: " & l.error)
  var held = l.get
  release(held)
  false

# Data directory -----------------------------------------------------------------------

type DirState = enum
  dsMissing
  dsEmpty
  dsLater
  dsUnfinished
  dsForeign

proc classify(dir: string): DirState =
  if not dirExists(dir):
    if fileExists(dir) or symlinkExists(dir):
      return dsForeign
    return dsMissing
  if fileExists(dir / JsonMarker):
    return dsLater
  if fileExists(dir / CreatingMarker):
    return dsUnfinished
  try:
    for kind, p in walkDir(dir, relative = true):
      if p != LockFile:
        return dsForeign
  except CatchableError as e:
    die(dir & " cannot be read: " & e.msg)
  dsEmpty

proc privateDir(path: string) =
  if not dirExists(path):
    if mkdir(cstring(path), Mode(0o700)) != 0 and errno != EEXIST:
      die("cannot make " & path & ": " & $strerror(errno))
  discard chmod(cstring(path), Mode(0o700))

proc removeEntries(dir: string, lockToo: bool, keepOwn = false) =
  ## `keepOwn`: but not the operator's own file.
  for d in OwnDirs:
    if dirExists(dir / d) or symlinkExists(dir / d):
      try:
        if symlinkExists(dir / d):
          removeFile(dir / d)
        elif keepOwn and d == "config":
          for kind, name in walkDir(dir / d, relative = true):
            if name == OwnChangesName:
              continue
            if kind == pcDir:
              removeDir(dir / d / name)
            else:
              removeFile(dir / d / name)
        else:
          removeDir(dir / d)
      except CatchableError as e:
        die("cannot remove " & dir / d & ": " & e.msg)
  var files = @[JsonMarker, JsonMarker & ".tmp", CreatingMarker]
  if lockToo:
    files.add(LockFile)
  for f in files:
    try:
      removeFile(dir / f)
    except CatchableError as e:
      die("cannot remove " & dir / f & ": " & e.msg)

proc writeAtomically(path, text: string) =
  try:
    writeFile(path & ".tmp", text)
    moveFile(path & ".tmp", path)
  except CatchableError as e:
    die("cannot write " & path & ": " & e.msg)

# Fingerprint & marker -----------------------------------------------------------------

proc fingerprint(c: NodeConfig): JsonNode =
  %*{
    "storage_library_blake3": hexOf(c.storageHash),
    "lez_rln_library_blake3": hexOf(c.lezRlnHash),
    "rln_library_blake3": hexOf(c.rlnHash),
    "membership_alloc_library_blake3": hexOf(c.membershipAllocHash),
    "delivery_library_blake3": hexOf(c.deliveryHash),
    "blockchain_library_blake3": hexOf(c.blockchainHash),
    "openmetrics_library_blake3": hexOf(c.openmetricsHash),
    "storage_primary_root": hexOf(c.storagePrimary),
    "lcn_storage_fetch_root": hexOf(c.storageFetch),
    "lcn_metrics_source_root": hexOf(c.metricsSource),
    "lez_rln_primary_root": hexOf(c.lezRlnPrimary),
    "rln_primary_root": hexOf(c.rlnPrimary),
    "membership_alloc_primary_root": hexOf(c.membershipAllocPrimary),
    "delivery_primary_root": hexOf(c.deliveryPrimary),
    "blockchain_v4_root": hexOf(c.blockchainV4),
    "blockchain_v3_root": hexOf(c.blockchainV3),
    "blockchain_v2_root": hexOf(c.blockchainV2),
    "blockchain_v1_root": hexOf(c.blockchainV1),
    "openmetrics_primary_root": hexOf(c.openmetricsPrimary),
    "storage_declaration_blake3": blake3Hex(c.storageDecl),
    "lez_rln_declaration_blake3": blake3Hex(c.lezRlnDecl),
    "rln_declaration_blake3": blake3Hex(c.rlnDecl),
    "membership_alloc_declaration_blake3": blake3Hex(c.membershipAllocDecl),
    "delivery_declaration_blake3": blake3Hex(c.deliveryDecl),
    "blockchain_declaration_blake3": blake3Hex(c.blockchainDecl),
    "openmetrics_declaration_blake3": blake3Hex(c.openmetricsDecl),
    "storage_entry_blake3": blake3Hex(c.storageEntry),
    "lez_rln_entry_blake3": blake3Hex(c.lezRlnEntry),
    "rln_entry_blake3": blake3Hex(c.rlnEntry),
    "membership_alloc_entry_blake3": blake3Hex(c.membershipAllocEntry),
    "delivery_entry_blake3": blake3Hex(c.deliveryEntry),
    "blockchain_entry_blake3": blake3Hex(c.blockchainEntry),
    "openmetrics_entry_blake3": blake3Hex(c.openmetricsEntry),
    "permissions_blake3": blake3Hex(c.permissions),
  }

proc pathsOf(c: NodeConfig, b: Build): JsonNode =
  %*{
    "module_host": c.moduleHost,
    "storage_library": c.storageLib,
    "lez_rln_library": c.lezRlnLib,
    "rln_library": c.rlnLib,
    "membership_alloc_library": c.membershipAllocLib,
    "delivery_library": c.deliveryLib,
    "blockchain_library": c.blockchainLib,
    "openmetrics_library": c.openmetricsLib,
    "blockchain_deployment": c.deployment,
    "logosd": b.logosd,
  }

proc instancesJson(names: InstanceNames): JsonNode =
  %*{
    "storage": names.storage,
    "lez_rln": names.lezRln,
    "rln": names.rln,
    "membership_alloc": names.membershipAlloc,
    "delivery": names.delivery,
    "blockchain": names.blockchain,
    "openmetrics": names.openmetrics,
  }

proc instancesFromMarker(m: JsonNode): InstanceNames =
  result = defaultInstanceNames()
  let j = m{"instances"}
  if not j.isNil and j.kind == JObject:
    result.storage = j{"storage"}.getStr(StorageInstance)
    result.lezRln = j{"lez_rln"}.getStr(LezRlnInstance)
    result.rln = j{"rln"}.getStr(RlnInstance)
    result.membershipAlloc = j{"membership_alloc"}.getStr(MembershipAllocInstance)
    result.delivery = j{"delivery"}.getStr(DeliveryInstance)
    result.blockchain = j{"blockchain"}.getStr(BlockchainInstance)
    result.openmetrics = j{"openmetrics"}.getStr(OpenmetricsInstance)

proc markerOf(
    c: NodeConfig, b: Build, setHash: string, genesis = ""
): JsonNode =
  %*{
    "format": JsonFormat,
    "program": "lcn-node",
    "network": networkName(c.network),
    "instances": instancesJson(c.instances),
    "fingerprint": fingerprint(c),
    "choices": {
      "network": networkName(c.network),
      "blockchain_port": int(c.port),
      "blend_port": int(c.blendPort),
      "metrics_port": int(c.metricsPort),
      "genesis": genesis,
    },
    "paths": pathsOf(c, b),
    "configuration_blake3": setHash,
  }

proc readMarker(dir: string): JsonNode =
  let path = dir / JsonMarker
  try:
    result = parseJson(readFile(path))
  except CatchableError as e:
    die(path & " cannot be read: " & e.msg & ". Reset the directory (lcn-node reset).")
  if result{"format"}.getInt != JsonFormat or result{"fingerprint"}.isNil or
      result{"fingerprint"}.kind != JObject or result{"choices"}.isNil or
      result{"choices"}.kind != JObject:
    die(
      path & " is not a format " & $JsonFormat &
        " marker. Upgrade or reset the directory."
    )

proc configOf(
    n: Node,
    port, blendPort, metricsPort: uint16,
    network = npDevnet,
    instances = defaultInstanceNames(),
    stateTransfers: openArray[LcnAppStateTransfer] = [],
    runtimeId = "assigned-by-init",
    genesisPath = "",
): NodeConfig =
  nodeConfig(
    n.build.paths,
    port = port,
    blendPort = blendPort,
    metricsPort = metricsPort,
    runtimeId = runtimeId,
    network = network,
    instances = instances,
    stateTransfers = stateTransfers,
    genesisPath = genesisPath,
  )

proc printConfig(c: NodeConfig) =
  say("  network profile              " & networkName(c.network))
  say("  storage library BLAKE3       " & hexOf(c.storageHash))
  say("  lez_rln library BLAKE3       " & hexOf(c.lezRlnHash))
  say("  rln library BLAKE3           " & hexOf(c.rlnHash))
  say("  membership_alloc BLAKE3      " & hexOf(c.membershipAllocHash))
  say("  delivery library BLAKE3      " & hexOf(c.deliveryHash))
  say("  blockchain library BLAKE3    " & hexOf(c.blockchainHash))
  say("  openmetrics library BLAKE3   " & hexOf(c.openmetricsHash))
  let bcHost = (if c.network == npDevnet: LoopbackHost else: WildcardHost)
  say(
    "  blockchain swarm/blend ports " & $c.port & " / " & $c.blendPort & " on " & bcHost
  )
  say("  openmetrics HTTP endpoint    http://127.0.0.1:" & $c.metricsPort & "/metrics")

proc interrupted(state: string) {.noreturn.} =
  say("lcn-node: " & signalName(firstSignal) & ": " & state)
  finish(interruptedStatus())

const BeforeStart = "stopped before logosd started"

proc interruptedBeforeStart() {.noreturn.} =
  interrupted(BeforeStart)

proc heldConfig(n: Node, abortAt = 1, state = BeforeStart): string =
  # `lcn-node changes` reads it while another lcn-node may.
  let current = n.dir / "config" / "current." & $getpid() & ".cbor"
  try:
    removeFile(current)
  except CatchableError:
    discard
  let g = n.ctl(
    ["daemon", "config", "get", "--format", "cbor", "--out", current], 30_000,
    abortAt = abortAt,
  )
  if g.aborted:
    interrupted(state)
  if g.code != 0:
    die("logosctl daemon config get: " & why(g))
  try:
    result = readFile(current)
    removeFile(current)
  except CatchableError as e:
    die("cannot read " & current & ": " & e.msg)

proc writeDiag(n: Node, abortAt = 0) =
  let diag = n.dir / "config" / "daemon-config.diag"
  try:
    removeFile(diag)
  except CatchableError:
    discard
  let d = n.ctl(
    ["daemon", "config", "get", "--format", "diag", "--out", diag],
    30_000,
    abortAt = abortAt,
  )
  if d.code != 0 and not d.aborted:
    warn("the readable copy config/daemon-config.diag was not written: " & why(d))

const
  AppliedName = "applied-own-changes"
  LinesBeside = ".own-changes" ## the end of the name, in config/replaced/

proc keepReplaced(n: Node, held, kind: string): string =
  ## Keeps the configuration that is about to be replaced, and returns its name in
  ## config/. It can hold what a module keeps secret, so it does not lie in logs/,
  ## which people send with a report. The lines of config/own-changes that it has are
  ## kept beside it (`storedValues`).
  privateDir(n.dir / "config" / ReplacedDir)
  result =
    ReplacedDir / kind & "-configuration-" & now().format("yyyyMMdd'-'HHmmss") & ".cbor"
  let path = n.dir / "config" / result
  try:
    writeFile(path, held)
    setFilePermissions(path, {fpUserRead, fpUserWrite})
    let applied = n.dir / "config" / AppliedName
    if fileExists(applied):
      writeMode(path & LinesBeside, readFile(applied), 0o600)
  except CatchableError as e:
    die("cannot keep the replaced configuration in " & path & ": " & e.msg)

proc moveReplaced(n: Node) =
  ## Those that an earlier lcn-node kept in logs/.
  var moved = 0
  try:
    for kind, name in walkDir(n.dir / "logs", relative = true):
      if kind == pcFile and "-configuration-" in name and name.endsWith(".cbor"):
        privateDir(n.dir / "config" / ReplacedDir)
        moveFile(n.dir / "logs" / name, n.dir / "config" / ReplacedDir / name)
        inc moved
  except CatchableError as e:
    warn("a replaced configuration stays in logs/: " & e.msg)
  if moved > 0:
    say(
      "  " & $moved & " replaced configuration" & (if moved == 1: "" else: "s") &
        " moved from logs/ to config/" & ReplacedDir & "/"
    )

proc lastConfigPath(n: Node): string =
  ## The configuration that lcn-node set last (`setConfig`).
  n.dir / "config" / "daemon-config.cbor"

proc nextConfigPath(n: Node): string =
  ## The one that it is about to set.
  n.dir / "config" / "next-daemon-config.cbor"

proc ownPath(n: Node): string =
  ## The operator's own rules and settings.
  n.dir / "config" / OwnChangesName

proc appliedPath(n: Node): string =
  ## The lines of `ownPath` that are in the configuration set last.
  n.dir / "config" / AppliedName

proc readOr(path, other: string): string =
  try:
    readFile(path)
  except CatchableError:
    other

proc lastSet(n: Node, held: string): string =
  ## The configuration that lcn-node set last. A signal can end lcn-node just after
  ## `daemon config set` took effect: then `held`, the session's, is the next one.
  let next = readOr(n.nextConfigPath, "")
  if next == held:
    next
  else:
    readOr(n.lastConfigPath, "")

proc configFrom(bytes: string): Result[LcnDaemonConfig, string] =
  decode(LcnDaemonConfig, bytes.toOpenArrayByte(0, bytes.high))

# Policy rules -------------------------------------------------------------------------

proc policyRules(dc: LcnDaemonConfig): seq[LcnApRule] =
  if dc.policy.kind == LcnDcPolicyKind.Capability_authority:
    result = dc.policy.arm_Capability_authority.rules

proc cborOf(r: LcnApRule): CborValue =
  canonicalPolicyCbor(toCbor(r))

proc key(v: CborValue): seq[byte] =
  encodeCbor(v)

proc without(rules, others: seq[LcnApRule]): seq[LcnApRule] =
  ## Those of `rules` that are not among `others`, each once: logosd holds a rule
  ## that stands twice in the file once.
  var known: HashSet[seq[byte]]
  for r in others:
    known.incl(key(cborOf(r)))
  for r in rules:
    if not known.containsOrIncl(key(cborOf(r))):
      result.add(r)

proc apart(r: LcnApRule): seq[CborValue] =
  ## A rule for each scope of `r`: together they say what `r` says.
  let v = cborOf(r)
  let scopes = v.lookup("scopes")
  if scopes.isNone or scopes.get.items.len < 2:
    return @[v]
  for scope in scopes.get.items:
    var entries: seq[CborEntry]
    for (k, x) in v.entries:
      entries.add((k, (if k.text == "scopes": cborArray(@[scope])
          else: x)))
    result.add(cborMap(entries))

proc shortDiag(v: CborValue): string =
  result = toDiag(v)
  if result.len > 700:
    result = result[0 ..< 700] & " …"

# The operator's own lines [IMPL-DECISION G1426] ---------------------------------------

type
  Applied = object ## A configuration with commands of `logosctl` run on it.
    bytes: seq[byte]
    faults, notes: seq[(int, string)] ## by the place of the command's line
    gave: Table[seq[byte], int] ## for each rule, the place of the line that gave it
    controls: seq[int] ## the lines that no command could give the running node
    aborted: bool

  Weakened = object
    name: string ## the instance
    module: string

  Own = object ## This build's configuration with the operator's own changes.
    bytes: seq[byte]
    file: Opt[string] ## config/own-changes as it was read; none: there is none
    lines: seq[OwnLine]
    meanings: seq[Meaning]
    notes: seq[(int, string)] ## `logosctl`'s, by the place in `lines`
    gave: Table[seq[byte], int] ## for each rule, the place in `lines` that gave it
    contracts: seq[ModuleContract] ## what the lines can name
    controls: seq[int] ## the places in `lines` that give control of the Runtime
    taken: seq[string] ## deny rules of the running node, as lines for the file
    takenMeanings: seq[Meaning]
    takenGave: Table[seq[byte], int] ## for each rule of theirs, the place in `taken`
    addition: string ## `taken` with its comments
    keys: seq[(string, seq[Path])]
      ## what was set on the running node and is among `taken`, by instance
    older: seq[(string, seq[Path])]
      ## the same, where the file has had another line since
    unheard: seq[(string, seq[Path])]
      ## the same, where the file's new line changes nothing of what the module is given
    examined: bool ## an instance holds a value that was set on the running node
    weak: seq[Weakened] ## without a permission that they cannot start without
    unread: string ## why the running node's own values are not known
    faults: seq[string]
    inFile: bool ## a fault is in the file, not in what the running node has
    changed: bool ## the lines are not those that were applied last
    aborted: bool

  Side = object ## What gives the names their meaning.
    paths: NodePaths
    instances: InstanceNames

const RulePlace = "policy.rules[" ## how logosd's note on a rule begins

proc interfacesLeft(own: Own, gave: Table[seq[byte], int]): seq[(int, string)] =
  ## [IMPL-DECISION G1425] The lines whose rule holds for a contract and not for the
  ## interfaces that its module implements, by their place in `gave`, which is `own`'s
  ## for the file's lines or for those taken over. Asked of the finished
  ## configuration: another line may have the interface.
  let dc = decode(LcnDaemonConfig, own.bytes).valueOr:
    return
  let rules = policyRules(dc)
  for x in interfaceNotes(dc):
    var note = x
    for c in own.contracts:
      # logosd knows the names of few interfaces, and a line needs the name.
      let root = hexOf(c.names.root)
      note = note.replace(root & " (" & c.called & ")", c.called).replace(root, c.called)
    let stop = note.find("] ")
    if not note.startsWith(RulePlace) or stop < 0:
      continue
    let i =
      try:
        parseInt(note[RulePlace.len ..< stop])
      except ValueError:
        continue
    if i in 0 .. rules.high:
      let its = (gave.getOrDefault(key(cborOf(rules[i])), -1), note[stop + 2 .. ^1])
      if its[0] >= 0 and its notin result:
        result.add(its)

proc side(n: Node, instances: InstanceNames): Side =
  Side(paths: n.build.paths, instances: instances)

proc workDir(n: Node): string =
  n.dir / "config" / "work." & $getpid()

proc clearWork(n: Node) =
  try:
    removeDir(n.workDir)
  except CatchableError as e:
    warn("cannot remove " & n.workDir & ": " & e.msg)

proc clearOldWork(n: Node) =
  ## What an lcn-node that was killed left.
  try:
    for kind, name in walkDir(n.dir / "config", relative = true):
      for prefix in ["work.", "current."]:
        if name.startsWith(prefix):
          let pid =
            try:
              parseInt(name[prefix.len .. ^1].split('.')[0])
            except ValueError:
              continue
          if kill(Pid(pid), 0) != 0 and errno == ESRCH:
            if kind == pcDir:
              removeDir(n.dir / "config" / name)
            else:
              removeFile(n.dir / "config" / name)
  except CatchableError as e:
    warn("cannot clean config/: " & e.msg)

proc scratch(n: Node, name: string, bytes: openArray[byte]): string =
  ## A file of `workDir`, which only this user can read.
  privateDir(n.workDir)
  result = n.workDir / name
  try:
    writeMode(result, toStr(bytes), 0o600)
  except CatchableError as e:
    die("cannot write " & result & ": " & e.msg)

proc withSetting(
    bytes: openArray[byte], command: seq[string]
): Result[seq[byte], string] =
  ## `daemon config module-config INSTANCE …` on a configuration.
  let line = ?parseLine(command)
  let instance = line.words[3]
  var dc = ?decode(LcnDaemonConfig, bytes)
  var modules = dc.modules.get(@[])
  let i = modules.findIt(it.instance == instance)
  if i < 0:
    return err("no operator instance " & instance)
  if modules[i].configuration.isNone:
    return err(instance & " declares no configuration")
  modules[i].provisioned_configuration = Opt.some(
    ?settingApplied(
      modules[i].configuration.get, modules[i].provisioned_configuration, command
    )
  )
  dc.modules = Opt.some(modules)
  dc.encode

proc runLines(n: Node, base: openArray[byte], meanings: openArray[Meaning]): Applied =
  ## Runs each command of `meanings` on a copy of `base`. `logosctl` checks each
  ## result as a whole configuration. A rule it sets too; a setting is set here, and
  ## no program gets its value as an argument.
  let path = n.scratch("configuration.cbor", base)
  proc settingOn(command: seq[string]): Outcome =
    let before = readBytes(path)
    let its = withSetting(before, command).valueOr:
      return Outcome(code: 1, errors: error)
    discard n.scratch("configuration.cbor", its)
    # Without a session, as `--file` checks what it writes.
    result = n.ctl(
      ["daemon", "config", "check", "@" & path],
      60_000,
      abortAt = 1,
      session = n.workDir / "none",
    )
    if result.code != 0:
      discard n.scratch("configuration.cbor", before)

  proc rulesNow(): seq[LcnApRule] =
    let dc = decode(LcnDaemonConfig, readBytes(path))
    if dc.isOk:
      policyRules(dc.get)
    else:
      @[]

  for i, m in meanings:
    let before =
      if m.kind.len > 0:
        rulesNow()
      else:
        @[]
    for command in m.commands:
      let o =
        if m.kind.len > 0:
          n.ctl(command & @["--file=" & path], 60_000, abortAt = 1)
        else:
          settingOn(command)
      if o.aborted:
        result.aborted = true
        n.clearWork()
        return
      if o.code != 0:
        result.faults.add((i, why(o)))
        break
      let notes = o.reply{"result", "notes"}
      if not notes.isNil and notes.kind == JArray:
        for x in notes:
          # Those on interfaces are for the finished configuration: `interfacesLeft`.
          if not x.getStr.startsWith(RulePlace) and (i, x.getStr) notin result.notes:
            result.notes.add((i, x.getStr))
    if m.kind.len > 0:
      let now = rulesNow()
      for r in now.without(before):
        result.gave[key(cborOf(r))] = i
      if m.kind in ["allow", "issue"] and
          (m.forControl or policyChange(before, now).refusal.isSome):
        result.controls.add(i)
  result.bytes = readBytes(path)
  n.clearWork()

proc gives(n: Node, command: seq[string]): Opt[CborValue] =
  ## The rule that a command writes into an empty policy.
  let empty = encode(LcnAuthorityPolicy(source: "lcn-node", rules: @[])).valueOr:
    die("an empty policy does not encode: " & error)
  let path = n.scratch("rule.cbor", empty)
  let o = n.ctl(command & @["--file=" & path], 60_000)
  let bytes = readBytes(path)
  n.clearWork()
  if o.code != 0:
    return
  let policy = decode(LcnAuthorityPolicy, bytes).valueOr:
    return
  if policy.rules.len == 1:
    return Opt.some(cborOf(policy.rules[0]))

proc namesFor(s: Side): NodeNames =
  let contracts = moduleContracts(s.paths).valueOr:
    die("this build's contracts cannot be read: " & error)
  nodeNames(s.instances, contracts)

proc activeInstances(dc: LcnDaemonConfig, other: InstanceNames): InstanceNames =
  ## The instances that a configuration has; `other` where it has none.
  result = other
  for m in dc.modules.get(@[]):
    case m.module
    of StorageModule:
      result.storage = m.instance
    of LezRlnModule:
      result.lezRln = m.instance
    of RlnModule:
      result.rln = m.instance
    of MembershipAllocModule:
      result.membershipAlloc = m.instance
    of DeliveryModule:
      result.delivery = m.instance
    of BlockchainModule:
      result.blockchain = m.instance
    of OpenmetricsModule:
      result.openmetrics = m.instance
    else:
      discard

proc namesIn(dc: LcnDaemonConfig, now: Side, names: NodeNames): NodeNames =
  ## What the names in a configuration mean that another build may have made: its
  ## instances, and the contracts of its packages. A package that is gone leaves
  ## those of `names`, this build's: most contracts are the same. `unread` names it.
  var paths = now.paths
  for m in dc.modules.get(@[]):
    if m.implementation.kind != LcnAppImplementationKind.Process_hosted_dynamic:
      continue
    let library = m.implementation.arm_Process_hosted_dynamic.artifact.local_path
    let package = library.parentDir.parentDir
    case m.module
    of StorageModule:
      paths.storagePackage = package
    of LezRlnModule:
      paths.lezRlnPackage = package
    of RlnModule:
      paths.rlnPackage = package
    of MembershipAllocModule:
      paths.membershipAllocPackage = package
    of DeliveryModule:
      paths.deliveryPackage = package
    of BlockchainModule:
      paths.blockchainPackage = package
    of OpenmetricsModule:
      paths.openmetricsPackage = package
    else:
      discard
  result.instances = namedInstances(activeInstances(dc, now.instances))
  result.contracts = moduleContracts(paths, whole = false).valueOr:
    @[]
  let its = result.contracts.mapIt(it.name).toHashSet
  for c in names.contracts:
    if c.name notin its:
      result.contracts.add(c)
      if c.name notin result.unread:
        result.unread.add(c.name)

func commandKey(command: seq[string]): string =
  command.join("\0")

type Written = object ## A rule of the running node as a line.
  rule: CborValue
  line: RuleLine
  command: string ## what the line gives there

proc asLine(n: Node, rule: CborValue, names: NodeNames): Result[Written, string] =
  ## The line is tried: it has to give exactly this rule.
  let line = ?lineOf(rule, names.contracts)
  let m = meaningOf(line.text, names)
  if m.faults.len > 0:
    return err(m.faults[0])
  if m.commands.len != 1:
    return err("the line that comes closest gives several rules")
  let got = n.gives(m.commands[0])
  if got.isNone or key(got.get) != key(rule):
    return err("the line that comes closest does not give the same rule: " & line.text)
  ok(Written(rule: rule, line: line, command: commandKey(m.commands[0])))

proc joined(
    rules: seq[Written], names: NodeNames
): seq[tuple[text, remark: string, rules: seq[CborValue]]] =
  ## The rules as few lines, each with a remark for the file. Rules for every
  ## version of a contract are one line without a version.
  let have = rules.mapIt(it.command).toHashSet
  var done: HashSet[string]
  for r in rules:
    if r.command in done:
      continue
    done.incl(r.command)
    if r.line.version.len == 0:
      result.add((r.line.text, "", @[r.rule]))
      continue
    let all = meaningOf(r.line.inVersion(r.line.module), names)
    let its = all.commands.mapIt(commandKey(it))
    if all.faults.len == 0 and its.allIt(it in have):
      for x in its:
        done.incl(x)
      let theirs = rules.filterIt(it.command in its).mapIt(it.rule)
      result.add((r.line.inVersion(r.line.module), "", theirs))
      continue
    var open: seq[string]
    for c in names.contracts:
      if c.name == r.line.module and c.version != r.line.version:
        let other = meaningOf(r.line.inVersion(called(c)), names)
        if other.faults.len == 0 and other.commands.anyIt(commandKey(it) notin have):
          open.add(c.version)
    let remark =
      if open.len == 0:
        ""
      else:
        r.line.module & " provides " & open.join(" and ") & " too, where the next line " &
          "refuses nothing. Without :" & r.line.version & " it is for all of them"
    result.add((r.line.text, remark, @[r.rule]))

proc ruleIndex(rules: seq[LcnApRule], one: CborValue): int =
  for i, r in rules:
    for x in apart(r):
      if key(x) == key(one):
        return i
  -1

proc takenHeader(): string =
  TakenMark & ", " & utc(now()).format("yyyy-MM-dd HH:mm") &
    " UTC: set with logosctl on this node\n"

proc ownRules(n: Node, base: seq[byte], now: Side, held: string): Own =
  ## `base`, this build's configuration, with the lines of config/own-changes run on
  ## it, and with the deny rules that somebody gave the running node: rules of
  ## `held`, the session's configuration (empty: none yet), which lcn-node did not
  ## set. Writes nothing but `workDir`, so it serves `lcn-node changes` and the check
  ## before `upgrade` stops the node too.
  result.bytes = base
  result.file = readOwn(n.ownPath).valueOr:
    result.faults.add(error)
    return
  result.lines = ownLines(result.file.get(""))
  let applied = ownLines(readOr(n.appliedPath, "")).mapIt(it.text).toHashSet
  result.changed = applied != result.lines.mapIt(it.text).toHashSet
  var names: NodeNames
  if result.lines.len > 0:
    names = namesFor(now)
    result.contracts = names.contracts
    proc fault(own: var Own, i: int, text: string) =
      own.inFile = true
      own.faults.add(
        "config/" & OwnChangesName & ", line " & $own.lines[i].number & ": " & text &
          "\n  " & said(own.lines[i].text)
      )

    for i, line in result.lines:
      result.meanings.add(meaningOf(line.text, names))
      for f in result.meanings[i].faults:
        result.fault(i, f)
    let run = n.runLines(base, result.meanings)
    for (i, text) in run.faults:
      result.fault(i, hushed(text, result.lines[i].text))
    result.notes = run.notes
    result.gave = run.gave
    result.controls = run.controls
    result.bytes = run.bytes
    result.aborted = run.aborted
    if result.aborted or result.faults.len > 0:
      return
  if held.len == 0:
    return

  let heldDc = configFrom(held).valueOr:
    die("the session's configuration does not decode: " & error)
  let last = configFrom(n.lastSet(held))
  # Without the one set last each deny counts as the operator's: lcn-node sets none.
  let live = policyRules(heldDc).without(
      if last.isOk:
        policyRules(last.get)
      else:
        @[]
    )
  let withLines = decode(LcnDaemonConfig, result.bytes).valueOr:
    die("the configuration with your own lines does not decode: " & error)
  var known: HashSet[seq[byte]]
  for r in policyRules(withLines):
    for x in apart(r):
      known.incl(key(x))
  var denies: seq[CborValue]
  for r in live:
    if r.kind == LcnApRuleKind.lcn_Ap_deny:
      for x in apart(r):
        if not known.containsOrIncl(key(x)):
          denies.add(x)
  if denies.len == 0:
    return

  if result.lines.len == 0:
    names = namesFor(now)
  result.contracts = names.contracts
  let heldNames = namesIn(heldDc, now, names)
  var written: seq[Written]
  var unsaid: seq[CborValue] ## what no line can say, or this build does not have
  proc sayRemoval(own: var Own) =
    ## The commands that take the rules of `unsaid` away. `logosctl` removes by place,
    ## and what stands behind moves up: one command for each rule, the last one first.
    let rules = policyRules(heldDc)
    let places = unsaid.mapIt(ruleIndex(rules, it)).deduplicate.sorted(Descending)
    let several = places.len > 1
    var text =
      "lcn-node drops no deny rule by itself. Write what " &
      (if several: "these rules are" else: "the rule is") & " for as a line in config/" &
      OwnChangesName & " if you still need it, and remove " &
      (if several: "the rules, in this order:" else: "the rule:")
    for at in places:
      text.add(
        "\n  lcn-node" & n.dirArg & " ctl policy remove-rule --index " & $at & (
          if sessionHeld(n.session): ""
          else: " --file " & quoteShell(n.session / "daemon-config.cbor")
        )
      )
    # The other scopes of such a rule go with it.
    let without = unsaid.mapIt(key(it)).toHashSet
    let more = written.filterIt(
      key(it.rule) notin without and ruleIndex(rules, it.rule) in places
    )
    if more.len > 0:
      text.add("\nThat takes this away too. As lines for the file:")
      for w in more:
        text.add("\n  " & w.line.text)
    own.faults.add(text)

  for rule in denies:
    let w = n.asLine(rule, heldNames)
    if w.isErr:
      unsaid.add(rule)
      result.faults.add(
        "a deny rule that was set with logosctl cannot be written into config/" &
          OwnChangesName & " (" & w.error & "):\n  " & shortDiag(rule)
      )
    else:
      written.add(w.get)
  if result.faults.len > 0:
    result.sayRemoval()
    return
  var have: HashSet[string]
  for m in result.meanings:
    for c in m.commands:
      have.incl(commandKey(c))
  var rules: seq[seq[CborValue]]
  for (text, remark, its) in joined(written, heldNames):
    let m = meaningOf(text, names)
    if m.faults.len > 0:
      unsaid.add(its)
      result.faults.add(
        "a deny rule that was set with logosctl does not fit this build: " & m.faults[0] &
          "\n  " & text
      )
      continue
    if m.commands.allIt(commandKey(it) in have):
      continue # The file says it already, under a present name.
    result.takenMeanings.add(m)
    result.taken.add(text)
    rules.add(its)
    if remark.len > 0:
      result.addition.add("# " & remark & "\n")
    result.addition.add(text & "\n")
  if result.faults.len > 0:
    result.sayRemoval()
    return
  if result.taken.len == 0:
    return
  let run = n.runLines(result.bytes, result.takenMeanings)
  for (i, text) in run.faults:
    unsaid.add(rules[i])
    result.faults.add(
      "a deny rule that was set with logosctl does not fit this build: " & text & "\n  " &
        result.taken[i]
    )
  if result.faults.len > 0:
    result.sayRemoval()
  result.aborted = run.aborted
  result.takenGave = run.gave
  result.bytes = run.bytes
  result.changed = true
  result.addition = takenHeader() & result.addition

# What was set on the running node -----------------------------------------------------

type
  NodeValue = object
    ## A value of `logosctl config stage` that the next configuration would replace, or
    ## that would stay with an instance which gets a new name.
    entry: LcnAppModule ## the instance in the next configuration
    name: string ## the instance that holds it
    value: seq[byte]
    base: Opt[seq[byte]] ## what the configuration gave the instance before
    declaration: seq[byte] ## of its configuration
    lines: string ## the lines of config/own-changes that were applied then
    stays: bool ## the instance is given what it was given before, so it keeps the value

  NodeValues = object
    values: seq[NodeValue]
    examined: bool ## an instance holds such a value, also one that it keeps
    weak: seq[Weakened]
    changed: seq[string]
      ## instances that get a new name and have other permissions than it gets
    unread: string
    aborted: bool

const Weak =
  "has not the permission " & HostAmbient &
  ", which it cannot start without: somebody took it away with logosctl"

proc giveBack(n: Node, own: Own, name: string): string =
  ## The command that gives a module its permission. `logosctl` needs a rule for it that
  ## logosd takes with its configuration alone.
  result =
    "while the node runs: lcn-node" & n.dirArg & " ctl permissions set " & name &
    " --host-ambient"
  var allowed = false
  for i, m in own.meanings:
    allowed = allowed or (m.kind != "deny" and SettingsMethod in own.lines[i].text)
  if not allowed:
    result.add(
      "\nThat needs this line in config/" & OwnChangesName & ", and a start with it: " &
        AddRule & " --subject-instance logosctl --scope runtime-control --method " &
        SettingsMethod
    )

proc strings(j: JsonNode, key = ""): seq[(string, string)] =
  ## Each text in `j` with the name of its field.
  if j.isNil:
    return
  case j.kind
  of JString:
    result.add((key, j.getStr))
  of JObject:
    for k, v in j:
      result.add(strings(v, k))
  of JArray:
    for v in j:
      result.add(strings(v, key))
  else:
    discard

func isObject(j: JsonNode): bool =
  not j.isNil and j.kind == JObject

proc bytesAt(j: JsonNode, key: string): seq[byte] =
  hex.fromHex(j{key}.getStr).get(@[])

proc lastRecord(c: JsonNode): JsonNode =
  ## The record that the next start of the instance takes: the one that waits, or the
  ## one in force.
  if c{"staged"}.isObject:
    c{"staged"}
  else:
    c{"current"}

proc entryOf(dc: LcnDaemonConfig, instance: string): Opt[LcnAppModule] =
  for m in dc.modules.get(@[]):
    if m.instance == instance:
      return Opt.some(m)

proc holder(
    m: LcnAppModule, transfers: seq[LcnAppStateTransfer], live: proc(x: string): bool
): string =
  ## The instance that `m` is now: before its state moved it has the old name.
  for t in transfers:
    if t.to == m.instance and live(t.`from`):
      return t.`from`
  if live(m.instance):
    return m.instance

proc comparePermissions(r: var NodeValues, m: LcnAppModule, name: string, its: JsonNode) =
  ## `its`: `permissions` of the Runtime's settings for the instance. Each of lcn-node's
  ## modules has `host-ambient` alone.
  if its.isNil or its.kind != JArray:
    return
  let want = (string(HostAmbient), hexOf(HostAmbientConstraints))
  let have = its.getElems.mapIt((it{"permission"}.getStr, it{"constraints"}.getStr))
  if want notin have:
    r.weak.add(Weakened(name: name, module: m.module))
  if name != m.instance and have != @[want]:
    r.changed.add(name)

proc keptConfigurations(n: Node): seq[(string, string)] =
  ## The configurations that lcn-node still has, the newest first, each with the file
  ## of the lines that it was made with.
  result.add((n.session / "daemon-config.cbor", n.appliedPath))
  result.add((n.lastConfigPath, n.appliedPath))
  var names: seq[(string, string)]
  try:
    for kind, name in walkDir(n.dir / "config" / ReplacedDir, relative = true):
      let at = name.find("-configuration-")
      if kind == pcFile and at >= 0 and name.endsWith(".cbor"):
        names.add((name[at .. ^1], name))
  except CatchableError as e:
    warn("config/" & ReplacedDir & " cannot be read: " & e.msg)
  for (_, name) in names.sorted(Descending):
    let path = n.dir / "config" / ReplacedDir / name
    result.add((path, path & LinesBeside))

proc showState(
    n: Node, instance, file: string
): Result[(seq[JsonNode], bool), string] =
  ## `logosctl state show`: what the store of the stopped node says, and whether a
  ## signal ended it.
  var args = @["state", "show"]
  if instance.len > 0:
    args.add(instance)
  let o = n.ctl(args & @["--config", "@" & file], 60_000, abortAt = 1)
  if o.aborted:
    return ok((newSeq[JsonNode](), true))
  let its = o.reply{"result", "instances"}
  if o.code != 0:
    return err(why(o))
  if its.isNil or its.kind != JArray:
    return err("its answer names no instances")
  ok((its.getElems, false))

proc storedValues(
    n: Node, next: seq[byte], transfers: seq[LcnAppStateTransfer]
): Result[NodeValues, string] =
  ## From the stopped node's store. A failure is not an answer: the store that
  ## `logosctl` refuses is one that `logosd` refuses too.
  var r: NodeValues
  if not dirExists(n.session / "state" / "store"):
    return ok(r) # No start came so far.
  defer:
    n.clearWork()
  let nextDc = ?decode(LcnDaemonConfig, next)
  let nextFile = n.scratch("next.cbor", next)
  let (all, ended) = ?n.showState("", nextFile)
  r.aborted = ended
  var live: Table[string, JsonNode]
  for x in all:
    live[x{"instance"}.getStr] = x
  for m in nextDc.modules.get(@[]):
    let name = holder(
      m,
      transfers,
      proc(x: string): bool =
        x in live,
    )
    if name.len == 0:
      continue
    let x = live.getOrDefault(name)
    r.comparePermissions(m, name, x{"permission_settings", "permissions"})
    let c = x{"configuration"}
    if not c.isObject:
      continue
    let record = c.lastRecord
    let last = c{"last_provisioned"}.getStr
    if not record.isObject or
        record{"provenance"}.getStr != "runtime-control-update" or
        record{"value_root"}.getStr == last:
      continue
    r.examined = true
    var its = NodeValue(entry: m, name: name)
    # The Runtime takes a provided value when it is not the one that it took last.
    its.stays =
      name == m.instance and last.len > 0 and x{"in_file", "value_root"}.getStr == last
    if its.stays:
      its.lines = readOr(n.appliedPath, "")
    let kept =
      if its.stays:
        newSeq[(string, string)]()
      else:
        n.keptConfigurations
    var seen: HashSet[seq[byte]]
    for (path, lines) in kept:
      let dc = configFrom(readOr(path, "")).valueOr:
        continue
      let entry = dc.entryOf(name).valueOr:
        continue
      let value = entry.provisioned_configuration.valueOr:
        continue
      if last.len == 0 or entry.configuration.isNone or seen.containsOrIncl(value):
        continue
      # One that an older lcn-node wrote can be refused as a whole: it is not the one.
      let (found, ended) = n.showState(name, path).valueOr:
        continue
      if ended:
        r.aborted = true
        return ok(r)
      if found.len == 1 and found[0]{"in_file", "value_root"}.getStr == last:
        its.base = Opt.some(value)
        its.declaration = entry.configuration.get
        its.lines = readOr(lines, "")
        break
    let (own, stopped) = ?n.showState(name, nextFile)
    if stopped:
      r.aborted = true
      return ok(r)
    if own.len == 1:
      its.value = own[0]{"configuration"}.lastRecord.bytesAt("value")
    if its.value.len == 0:
      if its.stays:
        continue
      return err("the value of " & name & " is not in its answer")
    r.values.add(its)
  ok(r)

proc runningValues(
    n: Node, next: seq[byte], held: string, transfers: seq[LcnAppStateTransfer]
): NodeValues =
  ## From the node while it runs, for `changes` and before `upgrade` stops it: what is
  ## read from the store then counts. The session's configuration is taken for the one
  ## that the node started with.
  let nextDc = decode(LcnDaemonConfig, next).valueOr:
    return
  let heldDc = configFrom(held).valueOr:
    return
  template ask(args: varargs[string]): JsonNode =
    let o = n.ctl(args, 15_000, abortAt = 1)
    if o.aborted:
      result.aborted = true
      return
    if o.code != 0:
      result.unread = why(o)
      return
    o.reply{"result", "state"}

  for m in nextDc.modules.get(@[]):
    let name = holder(
      m,
      transfers,
      proc(x: string): bool =
        heldDc.entryOf(x).isSome,
    )
    if name.len == 0:
      continue
    result.comparePermissions(m, name, ask("permissions", "get", name){"permissions"})
    let was = heldDc.entryOf(name).get
    if was.configuration.isNone:
      continue
    let record = ask("config", "get", name).lastRecord
    if not record.isObject or
        "runtime-control-update" notin strings(record{"provenance"}).mapIt(it[1]):
      continue
    let value = record.bytesAt("value")
    if value.len == 0 or Opt.some(value) == was.provisioned_configuration:
      continue
    result.examined = true
    result.values.add(
      NodeValue(
        entry: m,
        name: name,
        value: value,
        base: was.provisioned_configuration,
        declaration: was.configuration.get,
        lines: readOr(n.appliedPath, ""),
        stays:
          name == m.instance and
          m.provisioned_configuration == was.provisioned_configuration,
      )
    )

proc settingsOf(meanings: openArray[Meaning], instance: string): seq[Change] =
  ## What the lines of a file do to the configuration of `instance`, in their order.
  for m in meanings:
    if m.kind.len == 0:
      for command in m.commands:
        if command.len > 3 and command[3] == instance:
          result.add(changesOf(command))

proc takeValues(n: Node, own: var Own, now: Side, its: NodeValues) =
  ## Each key that was set on the running node, and that the next configuration would
  ## take away, as a line of config/own-changes.
  own.examined = its.examined
  own.weak = its.weak
  own.unread = its.unread
  own.aborted = own.aborted or its.aborted
  if own.aborted or its.values.len == 0:
    return
  let names = namesFor(now)
  own.contracts = names.contracts
  var meanings: seq[Meaning]
  var texts: seq[(string, NodeValue)]
  for v in its.values:
    let base = names.instances.filterIt(it.present == v.entry.instance)
    let live = Live(
      name: (if base.len > 0: base[0].base else: v.entry.instance),
      declaration: v.declaration,
      value: v.value,
      base: v.base,
      next: v.entry.provisioned_configuration.get(encodeCbor(cborMap())),
      before: settingsOf(
        ownLines(v.lines).mapIt(meaningOf(it.text, names)), v.entry.instance
      ),
      now: settingsOf(own.meanings, v.entry.instance),
    )
    if v.stays:
      let keys = unheard(live)
      if keys.len > 0:
        own.unheard.add((v.entry.instance, keys))
      continue
    let change = carried(live)
    if change.fault.len > 0:
      own.faults.add(change.fault)
      continue
    if change.older.len > 0:
      own.older.add((v.entry.instance, change.older))
    if change.line.len == 0:
      continue
    own.keys.add((v.entry.instance, change.keys))
    let m = meaningOf(change.line, names)
    if m.faults.len > 0:
      own.faults.add(
        "what was set on the running node for " & v.name & " cannot be written into config/" &
          OwnChangesName & " (" & m.faults[0] & "): " & change.keys.shown
      )
      continue
    meanings.add(m)
    texts.add((change.line, v))
  if own.faults.len > 0 or meanings.len == 0:
    return
  let run = n.runLines(own.bytes, meanings)
  own.aborted = run.aborted
  for (i, text) in run.faults:
    let (line, v) = texts[i]
    own.faults.add(
      "what was set on the running node for " & v.name & " does not fit this build: " &
        hushed(text, line) & "\n  " & said(line) &
        "\nTake it back on the node, with the build that it ran with: lcn-node" & n.dirArg &
        " ctl config stage " & v.name & " …"
    )
  if own.aborted or own.faults.len > 0:
    return
  own.bytes = run.bytes
  own.changed = true
  if own.addition.len == 0:
    own.addition = takenHeader()
  for i, (line, _) in texts:
    own.taken.add(line)
    own.takenMeanings.add(meanings[i])
    own.addition.add(line & "\n")

proc ownOf(
    n: Node,
    base: seq[byte],
    now: Side,
    held: string,
    transfers: seq[LcnAppStateTransfer] = @[],
): Own =
  ## `base` with everything that is the operator's: the lines and the deny rules
  ## (`ownRules`), and the values that were set on the running node. `transfers`: the
  ## instances that get a new name.
  result = n.ownRules(base, now, held)
  if result.aborted or result.faults.len > 0 or held.len == 0:
    return
  let its =
    if sessionHeld(n.session):
      n.runningValues(result.bytes, held, transfers)
    else:
      n.storedValues(result.bytes, transfers).valueOr:
        result.faults.add(
          "what was set on the running node cannot be read: logosctl state show: " & error
        )
        return
  # The state would be moved, and the node would not become ready.
  let weak = its.weak.mapIt(it.name)
  let stops = its.changed & (if transfers.len > 0: weak else: @[])
  for name in stops.deduplicate:
    result.faults.add(
      if name in weak:
        name & " " & Weak & ". Give it back before the upgrade, " &
          n.giveBack(result, name)
      else:
        name & " has other permissions than lcn-node gives, and they would not go with " &
          "its state. Set them back before the upgrade, " & n.giveBack(result, name)
    )
  if result.faults.len == 0:
    n.takeValues(result, now, its)

proc keepOwn(n: Node, own: Own): bool =
  ## Writes `own.taken` into config/own-changes, and the file itself where there is
  ## none. False: somebody changed it since it was read.
  if own.file.isSome and own.taken.len == 0:
    return true
  let present = readOwn(n.ownPath).valueOr:
    die(error)
  if present != own.file:
    return false
  var text = own.file.get(NewOwnChanges)
  if own.taken.len > 0:
    text = appended(text, own.addition)
  writeOwn(n.ownPath, text).isOkOr:
    die("cannot write " & n.ownPath & ": " & error)
  true

var hindering: seq[string]
  ## the operator's deny lines that can hide from lcn-node that the node is ready
var ownDenies: bool ## the operator has a deny rule; lcn-node sets none itself

proc hinders(own: Own): seq[string] =
  for i, m in own.meanings:
    if m.deliveryState or m.control:
      result.add("line " & $own.lines[i].number & ": " & own.lines[i].text)
  for i, m in own.takenMeanings:
    if m.deliveryState or m.control:
      result.add(own.taken[i])

proc plural(n: int, one: string): string =
  $n & " " & one & (if n == 1: "" else: "s")

proc withoutEffect(n: Node, name: string, keys: seq[Path]): string =
  "changed in config/" & OwnChangesName & ", without effect: " & name & ", " & keys.shown &
    ". The configuration gives " & name & " what it gave before, so what was set on the " &
    "running node holds. To take that back, while the node runs: lcn-node" & n.dirArg &
    " ctl config stage " & name & " " & keys.mapIt("--set " & it.shown & "=…").join(" ") &
    ". It counts from the next start of " & name

proc sayValues(n: Node, own: Own) =
  ## The keys that were set on the running node. Their values can be secret.
  for (name, keys) in own.keys:
    say(
      "  set on the running node: " & name & ", " & keys.shown & ". Written into config/" &
        OwnChangesName & ", since the configuration of " & name & " is set anew"
    )
  for (name, keys) in own.older:
    say(
      "  set on the running node, and in config/" & OwnChangesName &
        " since then: " & name & ", " & keys.shown & ". The file's line holds"
    )
  for (name, keys) in own.unheard:
    say("  " & n.withoutEffect(name, keys))

proc sayOwn(n: Node, own: Own, waits = 0) =
  ## `waits`: how long the start that follows waits for the modules, in seconds.
  hindering = hinders(own)
  ownDenies = (own.meanings & own.takenMeanings).anyIt(it.kind == "deny")
  let present = own.lines.mapIt(it.text).toHashSet
  let gone = ownLines(readOr(n.appliedPath, "")).filterIt(it.text notin present)
  for x in own.weak:
    say(
      "--- " & x.name & " " & Weak & ". It does not start, and the node does not become " &
        "ready. Give it back " & n.giveBack(own, x.name) &
        "\nThen start it: lcn-node" & n.dirArg & " ctl module start " & x.module &
        " --instance " & x.name & (
        if waits > 0:
          "\nlcn-node waits " & $waits & " s for the modules and then stops the node; " &
            "--startup-timeout gives you longer"
        else:
          ""
      )
    )
  if own.lines.len + own.taken.len + own.older.len + gone.len == 0:
    return
  let rules = own.meanings.countIt(it.kind.len > 0)
  say(
    "--- config/" & OwnChangesName & ": " & (
      if own.lines.len == 0:
        "no line yet"
      else:
        plural(own.lines.len, "line") & " of your own (" & plural(rules, "rule") & ", " &
          plural(own.lines.len - rules, "setting") & ")"
    )
  )
  for (i, note) in own.notes & own.interfacesLeft(own.gave):
    if own.meanings[i].kind == "deny":
      say("  line " & $own.lines[i].number & ": " & note)
  for i, m in own.meanings:
    for note in m.unchecked:
      say("  line " & $own.lines[i].number & ": " & note)
  # No command could give most of them to a running node, so each start names them.
  for i in own.controls:
    say(
      "  gives control of the Runtime: line " & $own.lines[i].number & ": " &
        own.lines[i].text
    )
  let denies = own.takenMeanings.countIt(it.kind.len > 0)
  if denies > 0:
    say(
      "  " & plural(denies, "deny rule") & " set with logosctl: written into config/" &
        OwnChangesName & ", so that the next start has it too"
    )
    let left = own.interfacesLeft(own.takenGave)
    for i, text in own.taken:
      if own.takenMeanings[i].kind.len == 0:
        continue
      say("    " & text)
      for note in own.takenMeanings[i].notes & left.filterIt(it[0] == i).mapIt(it[1]):
        say("      " & note)
  n.sayValues(own)
  if gone.len > 0:
    say("  taken out of config/" & OwnChangesName & ", so it no longer holds:")
    for l in gone:
      say("    " & said(l.text))
  for x in hindering:
    say("  can keep lcn-node from seeing that the node is ready: " & x)

proc noteApplied(n: Node, text: string) =
  ## Which lines are in the configuration that is set now.
  if readOr(n.appliedPath, "") == text and fileExists(n.appliedPath):
    return
  # A setting's value can be secret.
  writeAtomic(
    n.dir / "config", extractFilename(n.appliedPath), text.toOpenArrayByte(0, text.high)
  ).isOkOr:
    die("cannot write " & n.appliedPath & ": " & error)

proc noteApplied(n: Node, own: Own) =
  n.noteApplied((own.lines.mapIt(it.text) & own.taken).mapIt(it & "\n").join)

proc dieOfFaults(own: Own, state: string) {.noreturn.} =
  die(
    own.faults.join("\n") & "\n" & state & (
      if own.inFile:
        " Correct what is wrong, or put # before the line to go on without it. " &
          "`lcn-node changes` checks the file."
      else:
        ""
    )
  )

proc ownChanges(
    n: Node,
    base: seq[byte],
    now: Side,
    held: string,
    state: string,
    transfers: seq[LcnAppStateTransfer] = @[],
): Own =
  ## `ownOf`, with what is taken over written into the file before anything is set.
  ## `state`: what a fault leaves as it is.
  for attempt in 1 .. 5:
    result = n.ownOf(base, now, held, transfers)
    if result.aborted:
      interrupted(state)
    if result.faults.len > 0:
      dieOfFaults(result, state)
    if n.keepOwn(result):
      return
    say("config/" & OwnChangesName & " was changed just now: it is read again")
  die("config/" & OwnChangesName & " was changed at each of five attempts. " & state)

# What else was changed by hand --------------------------------------------------------

type HandChanges = object
  ## What the session's configuration holds that lcn-node did not set.
  any: bool ## it is not the one lcn-node set last
  known: bool ## that one can still be read
  going: seq[LcnApRule]
    ## policy rules that the next one does not have; never a deny rule (`ownOf`)
  back: seq[LcnApRule]
    ## lcn-node's own rules, changed or taken away, that the next one has
  backFile: seq[LcnApRule] ## the same of rules that config/own-changes gives

proc handChanges(
    n: Node, held: string, next, base: openArray[byte], own: Own
): HandChanges =
  ## Compares `held`, the session's configuration, with the one that lcn-node set
  ## last. The hash in lcn-node.json does not tell: an upgrade that did not finish
  ## has set another. `base`: `next` without the operator's own changes.
  let heldDc = configFrom(held).valueOr:
    die("the session's configuration does not decode: " & error)
  let nextDc = decode(LcnDaemonConfig, next).valueOr:
    die("this build's configuration does not decode: " & error)
  let baseDc = decode(LcnDaemonConfig, base).valueOr:
    die("this build's configuration does not decode: " & error)
  result.going = policyRules(heldDc).without(policyRules(nextDc)).filterIt(
      it.kind != LcnApRuleKind.lcn_Ap_deny
    )
  var last = configFrom(n.lastSet(held)).valueOr:
    result.any = true
    return
  result.known = true
  # `logosctl init` gave the first one its Runtime id.
  last.runtime.runtime_instance_id = heldDc.runtime.runtime_instance_id
  # Both as this build encodes them: an older one may have written other bytes.
  proc bytesOf(dc: LcnDaemonConfig): seq[byte] =
    encode(dc).valueOr:
      die("the configuration does not encode")
  result.any = bytesOf(last) != bytesOf(heldDc)
  result.going = result.going.without(policyRules(last))
  let back = policyRules(last).without(policyRules(heldDc))
  let returning = back.without(back.without(policyRules(nextDc)))
  result.backFile = returning.without(policyRules(baseDc))
  result.back = returning.without(result.backFile)

proc countOf(rules: seq[LcnApRule], what: string): string =
  ## "2 policy rules WHAT (1 allow, 1 deny)"; a `$1` in WHAT is the ending of a verb.
  const Names: array[LcnApRuleKind, string] =
    ["allow", "deny", "inspect", "issue", "revoke"]
  var kinds: seq[string]
  for k in LcnApRuleKind:
    let count = rules.countIt(it.kind == k)
    if count > 0:
      kinds.add($count & " " & Names[k])
  let one = rules.len == 1
  $rules.len & (if one: " policy rule " else: " policy rules ") &
    what % (if one: "es" else: "") & " (" & kinds.join(", ") & ")"

proc asLines(
    n: Node, rules: seq[LcnApRule], dc: LcnDaemonConfig, now: Side
): seq[string] =
  ## Rules of the configuration `dc` as lines for the file; one that no line can say
  ## as it is.
  let names = namesIn(dc, now, namesFor(now))
  for r in rules:
    for x in apart(r):
      let w = n.asLine(x, names)
      result.add(if w.isOk: w.get.line.text else: shortDiag(x))

proc sayReplaced(n: Node, h: HandChanges, kept: string, now: Side) =
  ## For `h.any`. `kept`: the name in config/ of the configuration that is replaced.
  if h.known:
    say(
      "  the configuration was changed by hand (it is not the one lcn-node set last): " &
        "it is replaced, and kept in config/" & kept
    )
  else:
    say(
      "  the configuration is replaced, and kept in config/" & kept &
        ". Whether it was changed by hand is not known: config/daemon-config.cbor, " &
        "the one lcn-node set last, cannot be read"
    )
  let comes = proc(rules: seq[LcnApRule]): string =
    if rules.len == 1: "comes back" else: "come back"
  if h.going.len > 0:
    let whose = if h.known: "of your own" else: "that this build does not set"
    say("  " & countOf(h.going, whose & " go$1 with it"))
    if h.known:
      say("  to keep one, put its line into config/" & OwnChangesName & ":")
      let heldDc = configFrom(readOr(n.dir / "config" / kept, "")).valueOr:
        die("the replaced configuration cannot be read again: " & error)
      for x in n.asLines(h.going, heldDc, now):
        say("    " & x)
  if h.back.len > 0:
    say(
      "  " &
        countOf(
          h.back, "of lcn-node's, changed or taken away by hand, " & comes(h.back)
        )
    )
    say(
      "  to keep away what such a rule allows, put a line with --kind deny into config/" &
        OwnChangesName
    )
  if h.backFile.len > 0:
    say(
      "  " &
        countOf(
          h.backFile,
          "of config/" & OwnChangesName & ", taken away by hand, " & comes(h.backFile),
        ) & ": take the line out of the file too"
    )
  if h.going.len + h.back.len + h.backFile.len > 0:
    say(
      "  the rules from before: lcn-node" & n.dirArg & " ctl policy show --file " &
        quoteShell(n.dir / "config" / kept)
    )

proc setConfig(n: Node, bytes: openArray[byte], step = ""): string =
  ## Sets the session's configuration, and returns it as logosd holds it.
  ## `config/daemon-config.cbor` is this one only from then on, not after a refused
  ## attempt.
  writeAtomically(n.nextConfigPath, toStr(bytes))
  let s = n.ctl(["daemon", "config", "set", "@" & n.nextConfigPath], 60_000, abortAt = 1)
  if s.aborted and step.len == 0:
    interruptedBeforeStart()
  if s.code != 0:
    die("logosctl daemon config set" & step & ": " & why(s))
  try:
    moveFile(n.nextConfigPath, n.lastConfigPath)
  except CatchableError as e:
    die("cannot write " & n.lastConfigPath & ": " & e.msg)
  n.heldConfig()

proc firstRun(n: Node, o: Opts): NodeConfig =
  let creating = n.dir / CreatingMarker
  writeAtomically(creating, "lcn-node first run, pid " & $getpid() & ", " & $now() & "\n")
  privateDir(n.dir / "config")
  privateDir(n.dir / "logs")

  let genesisPath =
    if o.genesis.len > 0:
      let p = normal(o.genesis)
      if not fileExists(p):
        die("--genesis file does not exist: " & p)
      p
    else:
      ""

  let port =
    if o.port > 0: uint16(o.port)
    elif o.network == npTestnet04: TestnetBlockchainPort
    else: freePort()
  var blendPort =
    if o.blendPort > 0: uint16(o.blendPort)
    elif o.network == npTestnet04: TestnetBlendPort
    else: freePort()
  while blendPort == port:
    blendPort = freePort()
  var metricsPort =
    if o.metricsPort > 0: uint16(o.metricsPort)
    elif o.network == npTestnet04: TestnetMetricsPort
    else: freePort()
  while metricsPort == port or metricsPort == blendPort:
    metricsPort = freePort()

  if o.port > 0 or o.blendPort > 0 or o.metricsPort > 0 or o.network == npTestnet04:
    checkPorts(port, blendPort, metricsPort, o.network)

  say("lcn-node: the first run in " & n.dir & " (network: " & networkName(o.network) & ")")

  # Daemon configuration. Before the keystore step, which takes a while: an unfinished
  # first run leaves the operator's file, and it can have a fault.
  result = configOf(
    n,
    port = port,
    blendPort = blendPort,
    metricsPort = metricsPort,
    network = o.network,
    instances = defaultInstanceNames(),
    genesisPath = genesisPath,
  )
  let own = n.ownChanges(
    result.bytes,
    n.side(result.instances),
    "",
    "The node was not started. The next start makes the first run again.",
  )

  # In default devnet mode (no custom --genesis), generate the standalone devnet
  # keystore via `lcn-keygen` in a child process [F6].
  let useDevnetKeygen = (o.network == npDevnet and genesisPath.len == 0)
  let keygen = n.dir / "keygen"
  if useDevnetKeygen:
    if dirExists(keygen):
      removeDir(keygen)
    privateDir(keygen)
    let bcLib =
      n.build.paths.blockchainPackage / "lib" / (DynlibFormat % "logos_blockchain_module")
    let bcCfgCddl =
      n.build.paths.blockchainPackage / "share" / "logos-blockchain-module" /
      "blockchain_config.cddl"
    say("--- the devnet keystore: a blockchain node's first start in keygen/ (logs/keystore.log)")
    let k = await(
      spawnChild(
        @[
          n.build.keygen,
          "--lib=" & bcLib,
          "--config-cddl=" & bcCfgCddl,
          "--deployment=" & n.build.paths.blockchainDeployment,
          "--standalone-config=" & n.build.blockchainStandaloneCfg,
          "--scratch=" & keygen / "scratch",
          "--out=" & keygen / "keystore.yaml",
        ],
        outPath = n.dir / "logs" / "keystore.log",
        errPath = n.dir / "logs" / "keystore.log",
      ),
      KeystoreTimeoutMs,
      abortAt = 1,
    )
    if k.aborted:
      interruptedBeforeStart()
    if k.code != 0 or k.timedOut or not fileExists(keygen / "keystore.yaml"):
      die(
        "the keystore step failed (" & why(k) & "); its log: " &
          n.dir / "logs" / "keystore.log"
      )
    removeDir(keygen / "scratch")

  let cfg = n.lastConfigPath
  writeAtomically(cfg, toStr(own.bytes))
  say(
    "--- the daemon configuration: config/daemon-config.cbor (" & $own.bytes.len &
      " bytes)"
  )
  printConfig(result)
  n.sayOwn(own)
  if signals() > 0:
    interruptedBeforeStart()

  # Session initialization.
  say("--- logosctl init: " & n.session)
  let i = n.ctl(["init", "--config", "@" & cfg], 60_000, abortAt = 1)
  if i.aborted:
    interruptedBeforeStart()
  if i.code != 0:
    die("logosctl init: " & why(i))
  n.noteApplied(own)
  if signals() > 0:
    interruptedBeforeStart()

  if useDevnetKeygen:
    # Install keystore (0600) in blockchain instance state before first start.
    let state = n.session / "state"
    for d in [state, state / "modules", state / "modules" / BlockchainInstance]:
      privateDir(d)
    let installed = state / "modules" / BlockchainInstance / "keystore.yaml"
    try:
      copyFile(keygen / "keystore.yaml", installed & ".tmp")
      setFilePermissions(installed & ".tmp", {fpUserRead, fpUserWrite})
      moveFile(installed & ".tmp", installed)
    except CatchableError as e:
      die("cannot install the keystore: " & e.msg)
    removeDir(keygen)
    say(
      "--- the keystore installed (0600): session/state/modules/blockchain/keystore.yaml"
    )

  let held = n.heldConfig()
  n.writeDiag(abortAt = 1)
  writeAtomically(
    n.dir / JsonMarker,
    pretty(
      markerOf(
        result,
        n.build,
        blake3Hex(held.toOpenArrayByte(0, held.high)),
        genesis = genesisPath,
      )
    ) & "\n",
  )
  try:
    removeFile(creating)
  except CatchableError as e:
    die("cannot remove " & creating & ": " & e.msg)
  say("--- the first run is done: " & JsonMarker & " written")

proc laterRun(n: Node, checked: NodeConfig, waits: int): NodeConfig =
  var c = checked
  var m = readMarker(n.dir)
  say("lcn-node: " & n.dir & " (made by this build)")
  let kept = m{"paths"}
  let before = kept{"logosd"}.getStr
  if before.len > 0 and before != n.build.logosd:
    previousLogosd = before

  let held = n.heldConfig()
  let heldHash = blake3Hex(held.toOpenArrayByte(0, held.high))
  let heldConfig = decode(LcnDaemonConfig, held.toOpenArrayByte(0, held.high)).valueOr:
    die("the session's configuration does not decode: " & error)
  var dc = decode(LcnDaemonConfig, c.bytes).valueOr:
    die("this build's configuration does not decode: " & error)
  dc.runtime.runtime_instance_id = heldConfig.runtime.runtime_instance_id
  c.bytes = encode(dc).valueOr:
    die("the configuration does not encode")
  let paths = pathsOf(c, n.build)
  let recorded = m{"configuration_blake3"}.getStr
  n.clearOldWork()
  n.moveReplaced()

  # The build that made the directory, run after another build's upgrade moved
  # the state: its instances are retired, and setting them again would only fail
  # the start and lose the entries `upgrade` continues from.
  for t in heldConfig.state_transfers.get(@[]):
    if dirExists(n.session / "state" / "modules" / t.to):
      die(
        "an upgrade did not finish, and it already moved the state of " & t.`from` & " to " &
          t.to & ". Run `lcn-node" & n.dirArg & " upgrade` with the newer build."
      )

  let base = c.bytes
  let own = n.ownChanges(
    base,
    n.side(c.instances),
    held,
    "The node was not started, and nothing was changed.",
  )
  c.bytes = own.bytes
  n.sayOwn(own, waits)
  if toStr(c.bytes) == held:
    if readOr(n.lastConfigPath, "") != held:
      writeAtomically(n.lastConfigPath, held)
    n.noteApplied(own)
    if recorded != heldHash or kept.isNil or kept != paths:
      m["configuration_blake3"] = %heldHash
      m["paths"] = paths
      writeAtomically(n.dir / JsonMarker, pretty(m) & "\n")
    return c

  say("--- the configuration logosd holds differs from this build's; it is set again:")
  let hand = n.handChanges(held, c.bytes, base, own)
  if hand.any:
    n.sayReplaced(hand, n.keepReplaced(held, "replaced"), n.side(c.instances))
  elif own.examined:
    # Until a start takes the new one, this one tells what was set on the running node.
    say("  the configuration before is kept in config/" & n.keepReplaced(held, "replaced"))
  proc heldPath(key: string): string =
    case key
    of "module_host":
      return heldConfig.runtime.module_host.get("")
    of "storage_library", "lez_rln_library", "rln_library", "membership_alloc_library",
        "delivery_library", "blockchain_library", "openmetrics_library":
      let inst =
        case key
        of "storage_library": c.instances.storage
        of "lez_rln_library": c.instances.lezRln
        of "rln_library": c.instances.rln
        of "membership_alloc_library": c.instances.membershipAlloc
        of "delivery_library": c.instances.delivery
        of "blockchain_library": c.instances.blockchain
        else: c.instances.openmetrics
      for mm in heldConfig.modules.get(@[]):
        if mm.instance == inst and
            mm.implementation.kind == LcnAppImplementationKind.Process_hosted_dynamic:
          return mm.implementation.arm_Process_hosted_dynamic.artifact.local_path
      return ""
    else:
      return kept{key}.getStr
  var changed = 0
  for (key, label) in PathNames:
    let was = heldPath(key)
    if was != paths[key].getStr:
      say("  " & label & ": " & was & " -> " & paths[key].getStr)
      inc changed
  if changed == 0 and not hand.any:
    say(
      if toStr(base) == held or own.changed:
        "  no path differs: your own lines do"
      else:
        "  no path differs: values logosd takes at each start do (grants, deadlines, " &
          "provisioned values)"
    )
  let setBytes = n.setConfig(c.bytes)
  n.noteApplied(own)
  n.writeDiag()
  m["configuration_blake3"] = %blake3Hex(setBytes.toOpenArrayByte(0, setBytes.high))
  m["paths"] = paths
  writeAtomically(n.dir / JsonMarker, pretty(m) & "\n")
  say("--- set; it applies at this start")
  c

# logosd -------------------------------------------------------------------------------

proc rotateLogs(logs: string) =
  for name in ["logosd.out", "logosd.err"]:
    let base = logs / name
    try:
      removeFile(base & "." & $KeptLogs)
      for i in countdown(KeptLogs - 1, 1):
        if fileExists(base & "." & $i):
          moveFile(base & "." & $i, base & "." & $(i + 1))
      if fileExists(base):
        moveFile(base, base & ".1")
    except CatchableError as e:
      warn("the logs were not rotated: " & e.msg)

proc logTail(n: Node, lines = 20): string =
  try:
    let all = readFile(n.dir / "logs" / "logosd.err").strip.splitLines
    all[max(0, all.len - lines) .. ^1].join("\n")
  except CatchableError:
    ""

proc commandOf(pid: int): string =
  when defined(linux):
    try:
      readFile("/proc/" & $pid & "/cmdline").replace('\0', ' ').strip
    except CatchableError:
      ""
  else:
    # Use non-setuid /usr/bin/pgrep rather than setuid /bin/ps so this also works
    # inside macOS's Nix build sandbox (where setuid exec fails with EPERM).
    let prefix = $pid & " "
    let o = await(spawnChild(@["/usr/bin/pgrep", "-lf", "."]), 10_000)
    for l in o.output.splitLines:
      let t = l.strip
      if t.startsWith(prefix):
        return t[prefix.len .. ^1].strip
    ""

proc hostsOf(pid: Pid): seq[(int, string)] =
  if pid <= 0:
    return
  let line = ModuleHostName & " --parent=" & $pid
  when defined(linux):
    try:
      for kind, p in walkDir("/proc", relative = true):
        if p.len == 0 or not p.allCharsInSet(Digits):
          continue
        var cmd = ""
        try:
          cmd = readFile("/proc" / p / "cmdline")
        except CatchableError:
          continue
        if cmd.strip(leading = false, chars = {'\0'}).replace('\0', ' ') == line:
          result.add((parseInt(p), line))
    except CatchableError:
      discard
  else:
    let o = await(spawnChild(@["/usr/bin/pgrep", "-fx", line]), 10_000)
    for l in o.output.splitLines:
      let t = l.strip
      if t.len > 0:
        try:
          result.add((parseInt(t), line))
        except ValueError:
          discard

proc checkEnded(lg: var Logosd, n: Node): bool =
  if lg.ended:
    return true
  if lg.own:
    var st: cint
    let w = waitpid(lg.pid, st, WNOHANG)
    if w == lg.pid:
      lg.ended = true
      lg.status = st
    elif w < 0 and errno == ECHILD:
      lg.ended = true
  elif lg.pid > 0:
    if kill(lg.pid, 0) != 0 and errno == ESRCH:
      lg.ended = true
  elif (getMonoTime() - lg.probedAt).ms >= 1000:
    lg.probedAt = getMonoTime()
    if not sessionHeld(n.session):
      lg.ended = true
  lg.ended

proc startLogosd(n: Node): Logosd =
  let logs = n.dir / "logs"
  privateDir(logs)
  rotateLogs(logs)
  let s = spawnChild(
    @[n.build.logosd, "--session-dir", n.session, "--log-level", "info"],
    outPath = logs / "logosd.out",
    errPath = logs / "logosd.err",
  )
  try:
    writeFile(logs / "logosd.pid", $s.pid & "\n")
  except CatchableError:
    discard
  Logosd(pid: s.pid, own: true)

# Stop (W3-S: logosd orchestrator runs storage, delivery, and openmetrics preparations)

type Stop = object
  base: int
  accepted: bool
  acceptedAt: MonoTime
  forceTerm, forceKill: bool
  termSent, killSent: bool
  termAt, killAt: MonoTime

proc level(s: Stop): int =
  signals() - s.base + 1

proc escalate(s: var Stop, lg: var Logosd, n: Node) =
  if lg.pid <= 0 or lg.checkEnded(n):
    return
  let l = s.level
  if (l >= 2 or s.forceTerm) and not s.termSent and not s.killSent:
    say("lcn-node: SIGTERM to logosd (pid " & $lg.pid & "): its own shutdown")
    discard kill(lg.pid, SIGTERM)
    s.termSent = true
    s.termAt = getMonoTime()
  if (l >= 3 or s.forceKill) and not s.killSent:
    say("lcn-node: SIGKILL to logosd (pid " & $lg.pid & ")")
    discard kill(lg.pid, SIGKILL)
    s.killSent = true
    s.killAt = getMonoTime()

proc stopNode(n: Node, lg: var Logosd, base: int): bool =
  ## Runs `daemon stop --wait` directly: W3-S preparations in `daemon-config.cbor`
  ## instruct the orchestrator to prepare `storage`, `delivery`, and `openmetrics`
  ## cleanly before shutting down. No `module stop`, so all intents stay `requested` (F2).
  var s = Stop(base: base)
  let t0 = getMonoTime()
  let hosts = hostsOf(lg.pid)
  say(
    "lcn-node: stopping the node: logosd (pid " & $lg.pid & ") with " & $hosts.len &
      " Module Hosts (Ctrl+C again: SIGTERM to logosd; a third time: SIGKILL)"
  )
  s.escalate(lg, n)
  if not lg.checkEnded(n) and s.level < 2:
    var
      t: MonoTime
      o: Outcome
      noSocket = false
    proc sendStop() =
      t = getMonoTime()
      o = n.ctl(
        ["daemon", "stop", "--wait"], (DaemonStopMs - 1000) div 2, abortAt = base + 1,
        limitMs = DaemonStopMs,
      )
      noSocket =
        o.code != 0 and not o.aborted and not o.timedOut and why(o).startsWith("no daemon")
    for attempt in 1 .. 2:
      say("--- daemon stop --wait")
      sendStop()
      # A closed terminal hangs up the launcher's process group more than once, and
      # a new child is in that group until its setpgid. posix_spawn keeps signals
      # blocked in it until the mask is set, after SIGDEF has made SIGHUP default
      # and after the setpgid, so a SIGHUP that came to the group in between ends it
      # then, before logosctl has run. That stop was never sent: it runs once more.
      if o.signal != SIGHUP or o.aborted or o.timedOut or attempt == 2:
        break
      say("SIGHUP ended daemon stop: running it once more")
    # No control socket: logosd has not opened it yet, or its shutdown runs and has
    # closed it, which comes after the preparations. A logosd of this launcher is
    # known by its answer to `status`. Of another launcher's nothing is known: asked
    # again, it opens the socket or it ends, and SIGTERM is for the one that does
    # neither.
    if noSocket and not lg.own:
      say("no control socket (" & why(o) & "): waiting for it, or for logosd's end")
      while noSocket and (getMonoTime() - t0).ms < SocketWaitMs and s.level < 2 and
          not lg.checkEnded(n):
        os.sleep(200)
        sendStop()
    let w = why(o)
    if o.code == 0:
      s.accepted = true
      s.acceptedAt = t
      say(o.output.strip)
      say("the control socket went " & secs(t) & " after the stop was sent")
    elif not o.aborted and not o.timedOut and "did not stop within" in w:
      s.accepted = true
      s.acceptedAt = t
      say("the shutdown was accepted; the control socket is still there after " & secs(t))
    elif lg.checkEnded(n):
      discard
    elif noSocket and lg.answered:
      s.accepted = true
      s.acceptedAt = t
      say("no daemon answers: the shutdown is already running (" & w & ")")
    elif not o.aborted and not o.timedOut and "the Runtime is shutting down" in w:
      # This stop joined the preparations of another one, and that one's shutdown
      # began first.
      s.accepted = true
      s.acceptedAt = t
      say("the shutdown is already running (" & w & ")")
    elif noSocket:
      say("logosd has no control socket: it has not got this stop (" & w & ")")
      s.forceTerm = true
    elif not o.aborted:
      say("daemon stop could not be delivered (" & w & ")")
      s.forceTerm = true
  while not lg.checkEnded(n):
    s.escalate(lg, n)
    let now = getMonoTime()
    if s.killSent:
      if (now - s.killAt).ms > KillWaitMs:
        say("lcn-node: logosd (pid " & $lg.pid & ") has not ended after SIGKILL")
        break
    elif s.accepted or s.termSent:
      let since = (if s.accepted: s.acceptedAt else: s.termAt)
      if not s.forceKill and (now - since).ms > LogosdExitMs:
        say(
          "logosd has not ended " & $(LogosdExitMs div 1000) & " s after " &
            (if s.accepted: "the accepted stop" else: "SIGTERM")
        )
        s.forceKill = true
    elif (now - t0).ms > LogosdExitMs:
      say("logosd has not ended, and its pid is not known: nothing more is sent")
      break
    os.sleep(100)
  if lg.ended:
    let since =
      if s.accepted: " (" & secs(s.acceptedAt) & " after the stop was sent)"
      else: " (" & secs(t0) & " after the stop began)"
    if lg.own:
      say("logosd " & describeStatus(lg.status) & since)
    else:
      say("logosd ended" & since)
  let t = getMonoTime()
  let hostDeadline = t + initDuration(milliseconds = HostWaitMs)
  var left = hostsOf(lg.pid)
  while left.len > 0 and getMonoTime() < hostDeadline:
    os.sleep(200)
    left = hostsOf(lg.pid)
  if hangups > 1:
    say("(SIGHUP came " & $hangups & " times; the repeats were ignored)")
  if left.len == 0:
    say("no Module Host left (" & secs(t) & ")")
    return lg.ended
  for (pid, cmd) in left:
    say("Module Host left: pid " & $pid & ": " & cmd)
  say("stop each with: kill <pid>")
  false

proc findDetachedLogosd(n: Node): Logosd =
  result = Logosd(own: false)
  try:
    let pid = parseInt(readFile(n.dir / "logs" / "logosd.pid").strip)
    let args = commandOf(pid).splitWhitespace
    if args.len > 2 and args[0].extractFilename == "logosd":
      for i in 1 ..< args.high:
        if args[i] == "--session-dir" and args[i + 1] == n.session:
          result.pid = Pid(pid)
  except CatchableError:
    discard

# Start --------------------------------------------------------------------------------

type Waited = enum
  wReady
  wStopped
  wFailed
  wInterrupted
  wEnded

proc classification(r: JsonNode): string =
  result = r{"failure"}.getStr
  let reason = r{"reason"}
  if not reason.isNil and reason.kind != JNull:
    let t = (if reason.kind == JString: reason.getStr else: $reason)
    result.add((if result.len > 0: ": " else: "") & t)
  if result.len == 0:
    result = "no classification"

const RefusalsToStop = 10 ## logosd can refuse a call for a moment while it starts.

proc refused(o: Outcome): bool =
  o.reply{"code"}.getStr == "NOT_AUTHORISED"

proc hidden(what, who: string): string =
  ## The node may run, and lcn-node cannot see it.
  "logosd refuses " & what & " to " & who &
    " (NOT_AUTHORISED), so lcn-node cannot see that the node is ready. " & (
    if hindering.len > 0:
      "Take this out of config/" & OwnChangesName & ", or name the methods that it is " &
        "for:\n  " & hindering.join("\n  ")
    elif ownDenies:
      "A deny rule in config/" & OwnChangesName & " can do that: lcn-node changes shows " &
        "what each line gives"
    else:
      "You have no deny rule in config/" & OwnChangesName & ", so the cause is not there"
  )

proc waitReady(
    n: Node, lg: var Logosd, module, instance: string, deadline: MonoTime
): (Waited, string) =
  let st = n.ctl(["module", "status", module, "--instance", instance], 10_000, abortAt = 1)
  if st.aborted:
    return (wInterrupted, "")
  if lg.checkEnded(n):
    return (wEnded, "")
  if st.refused:
    return (wFailed, hidden("module status", config.CtlInstance))
  if st.code != 0:
    return (wFailed, "module status " & module & ": " & why(st))
  let r0 = st.reply{"result"}
  if r0{"execution", "intent"}.getStr == "stopped":
    return (wStopped, "")
  let rev0 = text(r0{"execution", "revision"})
  var waiting = ""
  proc notRecovered(cls: string): string =
    "the orchestrator did not recover " & instance & ": it is still `error` (" & cls &
      ") at the revision it had when logosd started. Recover it with:\n  lcn-node" &
      n.dirArg & " ctl module recover " & instance
  while true:
    let left = (deadline - getMonoTime()).ms
    if left <= 0:
      if waiting.len > 0:
        return (wFailed, notRecovered(waiting))
      return (wFailed, instance & " did not become ready within the startup timeout")
    let w = n.ctl(
      ["module", "wait", module, "--instance", instance, "--state", "ready"],
      int(left),
      abortAt = 1,
    )
    if w.aborted:
      return (wInterrupted, "")
    if lg.checkEnded(n):
      return (wEnded, "")
    if w.code == 0:
      return (wReady, "")
    let r = w.reply{"result"}
    if w.code == 4 and not r.isNil and r{"state"}.getStr == "error":
      if r{"execution", "intent"}.getStr == "stopped":
        return (wStopped, "")
      let cls = classification(r)
      if text(r{"execution", "revision"}) == rev0:
        if waiting.len == 0:
          say(
            instance & " is `error` (" & cls & ") from before this start; waiting for " &
              "the orchestrator to recover it"
          )
        waiting = cls
        os.sleep(500)
        continue
      return (wFailed, instance & " failed: `error` (" & cls & ")")
    if w.timedOut or (w.code == 2 and (deadline - getMonoTime()).ms <= 0):
      if waiting.len > 0:
        return (wFailed, notRecovered(waiting))
      return (wFailed, instance & " did not become ready within the startup timeout")
    if w.refused:
      return (wFailed, hidden("module wait", config.CtlInstance))
    return (wFailed, instance & ": " & why(w))

proc waitDeliveryRunning(
    n: Node, lg: var Logosd, deliveryInstance: string, deadline: MonoTime
): (Waited, string) =
  ## `delivery_module` starts its inner stack asynchronously after `_MODULE_init`
  ## (`ready` != `running`); poll `node_state` until `"running"`.
  var refusals = 0
  while true:
    if signals() > 0:
      return (wInterrupted, "")
    if lg.checkEnded(n):
      return (wEnded, "")
    let left = (deadline - getMonoTime()).ms
    if left <= 0:
      if refusals > 0:
        return (wFailed, hidden("node_state of " & DeliveryModule, config.CliInstance))
      return (
        wFailed,
        "delivery did not reach node_state running within the startup timeout",
      )
    let callTimeout = int(min(left, 15_000'i64))
    let r = n.ctl(
      ["call", DeliveryModule, "node_state", "--instance", deliveryInstance],
      callTimeout,
      abortAt = 1,
    )
    if r.aborted:
      return (wInterrupted, "")
    if lg.checkEnded(n):
      return (wEnded, "")
    if r.code == 0:
      let res = r.reply{"result"}
      let st = res{"state"}.getStr
      if st == "running":
        return (wReady, "")
      if st == "failed":
        let reason = res{"reason"}.getStr("unknown reason")
        return (wFailed, "delivery inner node failed to start: " & reason)
    refusals = (if r.refused: refusals + 1 else: 0)
    if ownDenies and refusals >= RefusalsToStop:
      return (wFailed, hidden("node_state of " & DeliveryModule, config.CliInstance))
    os.sleep(200)

proc waitAllInstancesReady(
    n: Node, c: NodeConfig, lg: var Logosd, t0: MonoTime, timeoutS: int
): (Waited, string) =
  let deadline = t0 + initDuration(seconds = timeoutS)
  let statusDeadline = t0 + initDuration(milliseconds = StatusTimeoutMs)
  var refusals = 0
  while true:
    if signals() > 0:
      return (wInterrupted, "")
    if lg.checkEnded(n):
      return (wEnded, "")
    let s = n.ctl(["status"], 2000, abortAt = 1)
    if s.aborted:
      return (wInterrupted, "")
    if s.code == 0:
      lg.answered = true
      break
    refusals = (if s.refused: refusals + 1 else: 0)
    let late = getMonoTime() > statusDeadline
    if refusals > 0 and late or ownDenies and refusals >= RefusalsToStop:
      return (wFailed, hidden("status", config.CtlInstance))
    if late:
      return (
        wFailed,
        "logosd did not answer status within " & $(StatusTimeoutMs div 1000) & " s",
      )
    os.sleep(200)
  say(
    "--- logosd answers; waiting for all 7 modules (storage, lez_rln, rln, " &
      "membership_alloc, delivery, blockchain, openmetrics; at most " & $timeoutS & " s)"
  )
  for (module, instance) in instancesList(c.instances):
    let (w, text) = n.waitReady(lg, module, instance, deadline)
    case w
    of wReady:
      say(instance & " (" & module & ") is ready (" & elapsed(t0) & ")")
      if module == DeliveryModule:
        let (dw, dtext) = n.waitDeliveryRunning(lg, instance, deadline)
        case dw
        of wReady:
          say(instance & " (" & DeliveryModule & ") is running (" & elapsed(t0) & ")")
        else:
          return (dw, dtext)
    of wStopped:
      say(
        instance & " (" & module & ") is stopped: its intent is `stopped`, so logosd " &
          "leaves it unloaded. Start it with:\n  lcn-node" & n.dirArg &
          " ctl module start " & module & " --instance " & instance
      )
    else:
      return (w, text)
  (wReady, "")

proc summary(n: Node, c: NodeConfig, t0: MonoTime) =
  say("")
  say("lcn-node: the node is ready (" & elapsed(t0) & ")")
  let ls = n.ctl(["module", "ls"], 10_000, mode = "--text")
  if ls.code == 0:
    say(ls.output.strip(leading = false))
  say("")
  say("  network          " & networkName(c.network))
  say("  data directory   " & n.dir)
  say("  session          " & n.session)
  case c.network
  of npDevnet:
    say("  storage          127.0.0.1 (ephemeral port)")
    say("  lez_rln / rln    offline devnet registry (127.0.0.1:9)")
    say("  membership_alloc loopback libp2p allocation client")
    say("  delivery         127.0.0.1 (ephemeral TCP/QUIC port, RLN -> " & c.instances.rln & ")")
    say("  blockchain       127.0.0.1, swarm port " & $c.port & ", blend port " & $c.blendPort)
  of npTestnet04:
    say("  storage          0.0.0.0:" & $TestnetStoragePort)
    say("  lez_rln / rln    LEZ testnet (" & TestnetSequencerUrl & ")")
    say("  membership_alloc sponsored RLN allocation client")
    say(
      "  delivery         0.0.0.0, tcp/quic " & $TestnetDeliveryTcpPort & ", discv5 " &
        $TestnetDeliveryDiscv5Port & "/udp (preset logos.test)"
    )
    say("  blockchain       0.0.0.0, swarm port " & $c.port & "/udp, blend port " & $c.blendPort & "/udp")
  say("  openmetrics      http://127.0.0.1:" & $c.metricsPort & "/{health,metrics}")
  say("  logosd's log     " & n.dir / "logs" / "logosd.err")
  say("  logosctl         lcn-node" & n.dirArg & " ctl call blockchain_module cryptarchia_info")
  say("")
  say("Ctrl+C stops the node (again: SIGTERM to logosd; a third time: SIGKILL).")

proc startAndServe(n: Node, c: NodeConfig, o: Opts): int =
  let t0 = getMonoTime()
  var lg = startLogosd(n)
  say("--- logosd started (pid " & $lg.pid & "); its log: logs/logosd.err")
  let (outcome, failure) = n.waitAllInstancesReady(c, lg, t0, o.startupTimeoutS)

  case outcome
  of wInterrupted:
    say("lcn-node: " & signalName(firstSignal) & " during the start")
    discard n.stopNode(lg, 1)
    return interruptedStatus()
  of wEnded, wFailed:
    if outcome == wEnded:
      say("lcn-node: logosd " & describeStatus(lg.status) & " during the start")
    else:
      say("lcn-node: the start failed: " & failure)
    if previousLogosd.len > 0:
      say("  (another logosd build last ran this directory: " & previousLogosd & ")")
    say("logs/logosd.err ends:")
    say(n.logTail())
    discard n.stopNode(lg, signals())
    return 1
  else:
    discard

  n.summary(c, t0)
  while true:
    if signals() > 0:
      say("")
      say("lcn-node: " & signalName(firstSignal))
      let clean = n.stopNode(lg, 1)
      let code = (if lg.ended: exitCodeOf(lg.status) else: 1)
      return (if code == 0 and not clean: 1 else: code)
    if lg.checkEnded(n):
      say("")
      say("lcn-node: logosd " & describeStatus(lg.status) & "; its log ends:")
      say(n.logTail())
      discard n.stopNode(lg, signals())
      return exitCodeOf(lg.status)
    os.sleep(200)

# Commands -----------------------------------------------------------------------------

type SavedChoices = object
  network: NetworkProfile
  port, blendPort, metricsPort: uint16
  genesis: string
  instances: InstanceNames

proc readSavedChoices(dir: string, m: JsonNode): SavedChoices =
  let ch = m["choices"]
  let netStr = ch{"network"}.getStr(m{"network"}.getStr("devnet"))
  let port = ch{"blockchain_port"}.getInt
  let blendPort = ch{"blend_port"}.getInt
  let metricsPort = ch{"metrics_port"}.getInt
  if port <= 0 or port > 65535 or blendPort <= 0 or blendPort > 65535 or
      metricsPort <= 0 or metricsPort > 65535:
    die(dir / JsonMarker & " holds no valid ports. Reset the directory.")
  SavedChoices(
    network: parseNetwork(netStr),
    port: uint16(port),
    blendPort: uint16(blendPort),
    metricsPort: uint16(metricsPort),
    genesis: ch{"genesis"}.getStr(""),
    instances: instancesFromMarker(m),
  )

proc fingerprintCheck(n: Node, o: Opts): NodeConfig =
  let m = readMarker(n.dir)
  let saved = readSavedChoices(n.dir, m)
  if o.networkGiven and o.network != saved.network:
    die(
      "--network is a first-run choice: " & n.dir & " keeps " &
        networkName(saved.network) & ". lcn-node reset starts again with another."
    )
  for (given, kept, name) in [
    (o.port, int(saved.port), "--blockchain-port"),
    (o.blendPort, int(saved.blendPort), "--blend-port"),
    (o.metricsPort, int(saved.metricsPort), "--metrics-port"),
  ]:
    if given > 0 and given != kept:
      die(
        name & " is a first-run choice: " & n.dir & " keeps " & $kept &
          ". lcn-node reset starts again with another."
      )
  if o.genesis.len > 0 and normal(o.genesis) != saved.genesis:
    die(
      "--genesis is a first-run choice: " & n.dir & " keeps " &
        (if saved.genesis.len > 0: saved.genesis else: "built-in/default") &
        ". lcn-node reset starts again with another."
    )
  result = configOf(
    n,
    port = saved.port,
    blendPort = saved.blendPort,
    metricsPort = saved.metricsPort,
    network = saved.network,
    instances = saved.instances,
    genesisPath = saved.genesis,
  )
  let fp = fingerprint(result)
  var diffs: seq[string]
  var named = false
  for (key, label) in FingerprintNames:
    let kept = m["fingerprint"]{key}.getStr
    if kept != fp[key].getStr:
      diffs.add(
        "  " & label & ": " & (if kept.len > 0: kept else: "none") &
          " in the directory, " & fp[key].getStr & " in this build"
      )
      if key notin EntryNames and key != "permissions_blake3":
        named = true
  if diffs.len > 0:
    let only =
      if named: ""
      else:
        "\nNo library, root or declaration differs: another retained fact does (a module " &
          "name, strategy, artifact id, the place of a root, a state assignment, `requires`, " &
          "the requested permissions) or the permission settings a new instance gets."
    die(
      "this build is not the one that made " & n.dir & ":\n" & diffs.join("\n") & only &
        "\nOne data directory, one build: logosd keeps each instance's library, contracts " &
        "and declaration, and refuses an in-place change (G160). Run `lcn-node" &
        n.dirArg & " upgrade` to migrate persistent state via `state_transfers` without " &
        "losing keys/state, run the build that made the directory, or reset it (`lcn-node" &
        n.dirArg & " reset`; all state is lost)."
    )

proc cmdRun(o: Opts) =
  let n = resolveNode(o)
  checkSessionPath(n)
  checkAdx()
  var st = classify(n.dir)
  if st == dsForeign:
    die(
      n.dir & " is not empty and holds no lcn-node marker: lcn-node uses only a new or " &
        "empty directory, or one it made. Name another with --data-dir."
    )
  var c: NodeConfig
  if st == dsLater:
    c = n.fingerprintCheck(o)
  if st == dsMissing:
    try:
      createDir(n.dir.parentDir)
    except CatchableError as e:
      die("cannot make " & n.dir.parentDir & ": " & e.msg)
    if mkdir(cstring(n.dir), Mode(0o700)) != 0 and errno != EEXIST:
      die("cannot make " & n.dir & ": " & $strerror(errno))
  discard lockLauncher(n.dir).valueOr:
    die(error)
  if classify(n.dir) != st and not (st == dsMissing and classify(n.dir) == dsEmpty):
    die(n.dir & " changed while lcn-node started; run it again")
  if sessionHeld(n.session):
    die(
      "a node already runs on " & n.session & " (its launcher is gone). Stop it with: " &
        "lcn-node" & n.dirArg & " stop"
    )
  installSignals()
  if st == dsLater:
    c = n.laterRun(c, o.startupTimeoutS)
  else:
    if st == dsUnfinished:
      say(
        "lcn-node: " & n.dir &
          " holds an unfinished first run; it is removed and made again"
      )
      removeEntries(n.dir, lockToo = false, keepOwn = true)
    c = n.firstRun(o)
  if signals() > 0:
    interruptedBeforeStart()
  checkPorts(c.port, c.blendPort, c.metricsPort, c.network)
  finish(n.startAndServe(c, o))

proc findModuleByName(
    mods: openArray[LcnAppModule], modName: string
): (bool, LcnAppModule) =
  for m in mods:
    if m.module == modName:
      return (true, m)
  (false, LcnAppModule())

type UpgradePlan = object
  marker: JsonNode
  saved: SavedChoices
  held: string ## the session's configuration
  heldDc: LcnDaemonConfig
  transfers: seq[LcnAppStateTransfer]
  notes: seq[string]
  config: NodeConfig ## this build's, with `transfers`

proc planUpgrade(n: Node, state: string): UpgradePlan =
  ## What this build would make of the node; it changes nothing. `state`: what an
  ## interruption leaves.
  let m = readMarker(n.dir)
  let saved = readSavedChoices(n.dir, m)
  let held = n.heldConfig(abortAt = 1, state = state)
  let heldDc = decode(LcnDaemonConfig, held.toOpenArrayByte(0, held.high)).valueOr:
    die("the session's daemon-config does not decode: " & error)
  let runtimeId = heldDc.runtime.runtime_instance_id
  let heldMods = heldDc.modules.get(@[])
  # Only an upgrade writes `state_transfers`, and it removes them once every
  # instance is ready. Entries still here belong to one that did not finish.
  # They stay until this one does: dropping an unapplied entry starts its
  # replacement with empty state, and an applied one changes nothing
  # (HOST-CONFIG, "State transfer to a replacement instance").
  let pending = heldDc.state_transfers.get(@[])
  let curInstances = activeInstances(heldDc, saved.instances)

  proc configWith(
      instances: InstanceNames, transfers: seq[LcnAppStateTransfer]
  ): NodeConfig =
    configOf(
      n,
      port = saved.port,
      blendPort = saved.blendPort,
      metricsPort = saved.metricsPort,
      network = saved.network,
      instances = instances,
      stateTransfers = transfers,
      runtimeId = runtimeId,
      genesisPath = saved.genesis,
    )

  let candCfg = configWith(curInstances, @[])
  let candDc = decode(LcnDaemonConfig, candCfg.bytes).valueOr:
    die("candidate daemon-config does not decode: " & error)
  let candMods = candDc.modules.get(@[])

  var newInstances = curInstances
  var transfers = pending
  var notes: seq[string] = @[]
  for t in pending:
    notes.add(
      "  " & t.`from` & " -> " & t.to & " (from an upgrade that did not finish)"
    )

  proc hasState(instance: string): bool =
    dirExists(n.session / "state" / "modules" / instance)

  proc checkModule(modName, baseName: string, instField: var string) =
    let (hasOld, oldMod) = findModuleByName(heldMods, modName)
    let (hasNew, newMod) = findModuleByName(candMods, modName)
    if not hasOld or not hasNew:
      return
    if factEntry(oldMod) != factEntry(newMod):
      # The unfinished upgrade was another build's. If its transfer to this
      # instance was not applied, the entry stands and the instance takes this
      # build's facts. If it was, the state is the instance's, which is replaced
      # in its turn; `state_transfers` allows no chain, so the entry goes.
      for i in 0 ..< transfers.len:
        if transfers[i].to == oldMod.instance:
          let t = transfers[i]
          if hasState(t.`from`) and not hasState(t.to):
            return
          if hasState(t.`from`) or not hasState(t.to):
            die(
              "an earlier upgrade did not finish, and it is not clear whether the state of " &
                t.`from` & " or of " & t.to & " is the current one. Nothing was changed. " &
                "`logosctl --session-dir " & n.session & " state list` shows both."
            )
          transfers.delete(i)
          break
      let nextInst = nextGeneration(baseName, oldMod.instance)
      instField = nextInst
      transfers.add(
        LcnAppStateTransfer(
          `from`: oldMod.instance,
          to: nextInst,
          mode: LcnAppStateTransferModeChoice(
            kind: LcnAppStateTransferModeChoiceKind.Move
          ),
        )
      )
      notes.add(
        "  " & modName & ": " & oldMod.instance & " -> " & nextInst &
          " (state_transfers mode=move)"
      )

  checkModule(StorageModule, StorageInstance, newInstances.storage)
  checkModule(LezRlnModule, LezRlnInstance, newInstances.lezRln)
  checkModule(RlnModule, RlnInstance, newInstances.rln)
  checkModule(MembershipAllocModule, MembershipAllocInstance, newInstances.membershipAlloc)
  checkModule(DeliveryModule, DeliveryInstance, newInstances.delivery)
  checkModule(BlockchainModule, BlockchainInstance, newInstances.blockchain)
  checkModule(OpenmetricsModule, OpenmetricsInstance, newInstances.openmetrics)

  UpgradePlan(
    marker: m,
    saved: saved,
    held: held,
    heldDc: heldDc,
    transfers: transfers,
    notes: notes,
    config:
      if transfers.len == 0:
        candCfg
      else:
        configWith(newInstances, transfers),
  )

proc newDeclarations(p: UpgradePlan, own: Own): seq[string] =
  ## [SPEC CONFIG l.261] The operator's own values for a module whose configuration
  ## this build declares otherwise: that they fit does not say that they mean the same.
  let next = decode(LcnDaemonConfig, own.bytes).valueOr:
    return
  for m in next.modules.get(@[]):
    for t in p.transfers:
      if t.to != m.instance:
        continue
      let was = p.heldDc.entryOf(t.`from`)
      if was.isNone or was.get.configuration == m.configuration:
        continue
      let keys =
        settingsOf(own.meanings & own.takenMeanings, m.instance).mapIt(it.path).deduplicate
      if keys.len > 0:
        result.add(
          "this build declares the configuration of " & m.instance &
            " anew. Check that your own values still mean what you want: " & keys.shown
        )

proc movedAllows(n: Node, own: Own, p: UpgradePlan): seq[string] =
  ## [IMPL-DECISION G1426] The lines that would allow another version of a contract.
  if not own.meanings.anyIt(it.current.len > 0):
    return
  let now = n.side(p.config.instances)
  let names = namesFor(now)
  let before = namesIn(p.heldDc, now, names)
  for i, m in own.meanings:
    let moved = m.movedTo(before, names)
    if moved.isSome:
      var text =
        "line " & $own.lines[i].number & ": " & moved.get & "\n    " & own.lines[i].text
      # Those of the file, and those that were set on the running node.
      let denies = own.meanings & own.takenMeanings
      for j, deny in denies:
        if deny.leftBy(m, before, names) and not deny.repeatedIn(denies, m, names):
          text.add(
            "\n    A deny for " & deny.only & " alone might no longer limit what it " &
              "allows. To keep the limit, add such a line for " &
              names.versions(m.current)[0].called &
              ", or one without a version, which is for all of them:\n      " & (
              if j < own.meanings.len:
                "line " & $own.lines[j].number & ": " & own.lines[j].text
              else:
                own.taken[j - own.meanings.len]
            )
          )
      result.add(text)

proc sayGrants(n: Node, p: UpgradePlan) =
  ## [IMPL-DECISION G1426] The grants that somebody issued to an instance which gets a
  ## new name, or on its provider: they stay with the old one. Asked while a node
  ## runs, before or after.
  if p.transfers.len == 0:
    return
  let old = p.transfers.mapIt(it.`from`)
  let ls = n.ctl(["module", "ls"], 15_000, abortAt = 1)
  let grants = n.ctl(["grant", "ls", "--status", "active"], 15_000, abortAt = 1)
  if ls.code != 0 or grants.code != 0:
    # Without an `inspect` rule the Authority shows nobody its grants. Where no rule
    # lets anybody issue one there are none.
    if not grants.aborted and
        policyRules(p.heldDc).anyIt(it.kind == LcnApRuleKind.lcn_Ap_issue):
      say(
        "  grants that were issued by hand to an instance that gets a new name end with " &
          "it. They cannot be listed: " & why(if ls.code != 0: ls else: grants)
      )
    return
  var present: HashSet[string]
  for record in ls.reply{"result"}.getElems & ls.reply{"result", "modules"}.getElems:
    let texts = strings(record)
    if not texts.anyIt(it[0] == "module_instance_id" and it[1] in old):
      for (k, v) in texts:
        if k == "module_provider_id":
          present.incl(v)
  var lines: seq[string]
  for g in grants.reply{"result", "grants"}.getElems:
    if g{"issuer", "kind"}.getStr != "module":
      continue
    let target = g{"target", "module_instance_id"}.getStr
    let its = strings(g{"scopes"})
    if target in old or its.anyIt(it[1] in old) or (
      present.len > 0 and
      its.anyIt(it[0] == "module_provider_id" and it[1] notin present)
    ):
      lines.add(
        "    " & g{"grant_id"}.getStr & ", for " & target & ": " &
          g{"scopes"}.getElems.mapIt(it{"kind"}.getStr).join(", ")
      )
  if lines.len > 0:
    say(
      "  grants issued by hand that name an instance which gets a new name. They are not " &
        "carried over; issue them again (lcn-node" & n.dirArg & " ctl grant issue):"
    )
    for l in lines:
      say(l)

proc cmdUpgrade(o: Opts) =
  ## State-preserving L3 upgrade via `state_transfers` (`mode: "move"`):
  ## 1. Check config/own-changes, with what was set on the running node, against
  ##    this build. Then stop logosd cleanly if it runs (`daemon stop --wait`).
  ## 2. Inspect existing `daemon-config.cbor` in `<data-dir>/session`.
  ## 3. Identify every stateful module whose retained facts (library BLAKE3 hash,
  ##    contract roots, config declaration, etc.) differ from this build.
  ## 4. Mint a new generation instance name (`<base>_gN`) and emit a `move`
  ##    `state_transfers` entry for each changed module.
  ## 5. Apply via `logosctl daemon config set`, start logosd to execute the atomic
  ##    state moves and verify all 7 instances reach `ready`, cleanly stop logosd,
  ##    write the clean post-upgrade config (without already-applied transfers),
  ##    and update `lcn-node.json`.
  let n = resolveNode(o)
  checkSessionPath(n)
  checkAdx()
  if classify(n.dir) != dsLater:
    die(n.dir & " holds no " & JsonMarker & ": nothing to upgrade (run lcn-node first)")
  discard lockLauncher(n.dir).valueOr:
    die(error & ": stop the running launcher before upgrading")
  installSignals()
  n.clearOldWork()

  let ran = sessionHeld(n.session)
  if ran:
    const Runs = "The node still runs, and nothing was changed."
    let p = n.planUpgrade(Runs)
    let own =
      n.ownOf(p.config.bytes, n.side(p.config.instances), p.held, p.transfers)
    if own.aborted or signals() > 0:
      interrupted(Runs)
    if own.faults.len > 0:
      own.dieOfFaults(Runs)
    n.sayGrants(p)
    say("lcn-node upgrade: stopping running logosd before applying state_transfers")
    var runningLg = findDetachedLogosd(n)
    let clean = n.stopNode(runningLg, 0)
    if not runningLg.ended or not clean:
      die("failed to cleanly stop running logosd before upgrade")

  let p = n.planUpgrade(BeforeStart)
  # Before anything is written: a busy port must not leave a half-set upgrade.
  checkPorts(p.saved.port, p.saved.blendPort, p.saved.metricsPort, p.saved.network)
  n.moveReplaced()
  let now = n.side(p.config.instances)
  let base = p.config.bytes
  let own = n.ownChanges(
    base,
    now,
    p.held,
    if ran:
      "The node is stopped, and its configuration was not changed: the build that it ran " &
        "with starts it again."
    else:
      "Nothing was changed.",
    p.transfers,
  )

  if p.transfers.len == 0:
    say("lcn-node upgrade: all 7 modules match this build; no state_transfers needed")
    n.sayOwn(own)
    for x in n.movedAllows(own, p):
      say("  " & x)
    let differs = toStr(own.bytes) != p.held
    var setBytes = p.held
    if differs:
      let hand = n.handChanges(p.held, own.bytes, base, own)
      let keptName = n.keepReplaced(p.held, "pre-upgrade")
      if hand.any:
        n.sayReplaced(hand, keptName, now)
      else:
        say("  the configuration before this upgrade is kept in config/" & keptName)
      setBytes = n.setConfig(own.bytes)
    n.noteApplied(own)
    # The session holds this build's configuration, and the marker can name another
    # build or other instances all the same: for one, an upgrade that ended after its
    # last set wrote neither the marker nor the readable copy. A start then refuses
    # the directory.
    let stale =
      p.marker["fingerprint"] != fingerprint(p.config) or
      p.saved.instances != p.config.instances
    if differs or stale:
      n.writeDiag()
      writeAtomically(
        n.dir / JsonMarker,
        pretty(
          markerOf(
            p.config,
            n.build,
            blake3Hex(setBytes.toOpenArrayByte(0, setBytes.high)),
            genesis = p.saved.genesis,
          )
        ) & "\n",
      )
    if differs:
      say("lcn-node upgrade: updated non-retained configuration/paths in place")
    elif stale:
      say(
        "lcn-node upgrade: " & JsonMarker & " named another build or other instances than " &
          "the configuration that the session holds; it names this build now"
      )
    quit(0)

  say(
    "lcn-node upgrade: migrating " & $p.transfers.len &
      " module(s) with state_transfers:"
  )
  for line in p.notes:
    say(line)
  n.sayOwn(own)
  for x in n.movedAllows(own, p):
    say("  " & x)
  let hand = n.handChanges(p.held, own.bytes, base, own)
  let keptName = n.keepReplaced(p.held, "pre-upgrade")
  if hand.any:
    n.sayReplaced(hand, keptName, now)
  else:
    say("  the configuration before this upgrade is kept in config/" & keptName)
  say(
    "  the state is moved, not copied: the way back is a copy of " & n.session / "state" &
      " made while the node was stopped"
  )
  for x in p.newDeclarations(own):
    say("  " & x)
  say("--- applying upgrade daemon-config.cbor via logosctl daemon config set")
  let appliedBefore = readOr(n.appliedPath, "")
  discard n.setConfig(own.bytes)
  n.noteApplied(own)

  let t0 = getMonoTime()
  var lg = startLogosd(n)
  say(
    "--- logosd started (pid " & $lg.pid &
      ") to execute state_transfers and verify all 7 modules reach ready"
  )
  let (outcome, failure) = n.waitAllInstancesReady(p.config, lg, t0, o.startupTimeoutS)
  if outcome != wReady:
    if outcome == wInterrupted:
      say("lcn-node upgrade: " & signalName(firstSignal) & " during upgrade")
      discard n.stopNode(lg, 1)
      finish(interruptedStatus())
    if outcome == wEnded:
      say("lcn-node upgrade: logosd " & describeStatus(lg.status) & " during upgrade")
    else:
      say("lcn-node upgrade: failed: " & failure)
    say("logs/logosd.err ends:")
    say(n.logTail())
    let noLock =
      "the transfer source is hosted and its restart lock is missing" in n.logTail(500)
    discard n.stopNode(lg, signals())
    if noLock:
      # [IMPL] logosd looks at every transfer before it applies one, so nothing was moved.
      # An upgrade that ends well takes its transfers out of the configuration. So a source
      # that one of them made is an instance that never ran: the build of that upgrade can
      # finish it, but not on this one's configuration. Else its lock file was there.
      let made = p.heldDc.state_transfers.get(@[]).mapIt(it.to)
      let neverRan = p.transfers.filterIt(it.`from` in made).mapIt(it.`from`)
      discard n.setConfig(p.held.toOpenArrayByte(0, p.held.high), ", the one from before")
      n.noteApplied(appliedBefore)
      say(
        "lcn-node upgrade: nothing was moved, and the configuration from before is set " &
          "again. " & (
          if neverRan.len > 0:
            "An earlier upgrade moved the state of " & neverRan.join(", ") &
              ", which never ran since, and logosd moves no state from such a one. Run " &
              "`lcn-node" & n.dirArg &
              " upgrade` once with the build of that earlier upgrade, and then this one again"
          else:
            "logosd's log names a lock file that is gone from the session's directory, and " &
              "without it logosd moves no state. Start the node once with the build that it " &
              "ran with, until it is ready, and stop it: that makes the file. Then run this " &
              "upgrade again"
        )
      )
    finish(1)

  # Confirm transferred state directories exist under the new generation instance names.
  for tr in p.transfers:
    let dstState = n.session / "state" / "modules" / tr.to
    if not dirExists(dstState):
      discard n.stopNode(lg, signals())
      die(
        "state_transfers verification failed: expected state directory " & dstState &
          " does not exist"
      )
    say("  verified preserved state directory: session/state/modules/" & tr.to)
  if not ran:
    n.sayGrants(p)

  say("--- all 7 modules ready after upgrade; stopping logosd cleanly")
  let cleanStop = n.stopNode(lg, signals())
  if not lg.ended or not cleanStop:
    die("logosd did not stop cleanly after upgrade")

  # Write clean post-upgrade daemon-config (removing already-applied state_transfers)
  # and update lcn-node.json so normal `lcn-node` runs match immediately.
  let cleanCfg = configOf(
    n,
    port = p.saved.port,
    blendPort = p.saved.blendPort,
    metricsPort = p.saved.metricsPort,
    network = p.saved.network,
    instances = p.config.instances,
    runtimeId = p.heldDc.runtime.runtime_instance_id,
    genesisPath = p.saved.genesis,
  )
  # Somebody may have changed it, or the file, while logosd ran for the upgrade.
  let after = n.heldConfig(abortAt = 0)
  let ownAfter = n.ownChanges(
    cleanCfg.bytes,
    now,
    after,
    "The state was moved already. Run `lcn-node" & n.dirArg &
      " upgrade` again to finish.",
  )
  let handAfter = n.handChanges(after, ownAfter.bytes, cleanCfg.bytes, ownAfter)
  if handAfter.any or ownAfter.changed:
    say("--- the configuration, after the upgrade:")
  if ownAfter.changed:
    n.sayOwn(ownAfter)
  if handAfter.any:
    n.sayReplaced(handAfter, n.keepReplaced(after, "replaced"), now)
  let heldAfter = n.setConfig(ownAfter.bytes, " (post-upgrade cleanup)")
  n.noteApplied(ownAfter)
  n.writeDiag()
  writeAtomically(
    n.dir / JsonMarker,
    pretty(
      markerOf(
        cleanCfg,
        n.build,
        blake3Hex(heldAfter.toOpenArrayByte(0, heldAfter.high)),
        genesis = p.saved.genesis,
      )
    ) & "\n",
  )
  say(
    "lcn-node upgrade: complete (" & elapsed(t0) &
      ") — keys and module state preserved without reset"
  )
  finish(0)

proc cmdStop(o: Opts) =
  let n = resolveNode(o)
  if not sessionHeld(n.session):
    say("lcn-node: no node runs on " & n.session)
    quit(0)
  installSignals()
  var lg = findDetachedLogosd(n)
  if lg.pid <= 0:
    say(
      "lcn-node: logs/logosd.pid names no logosd of this session; the stop cannot " &
        "escalate or check its Module Hosts"
    )
  let clean = n.stopNode(lg, 0)
  quit(if lg.ended and clean: 0 else: 1)

proc onThisSession(n: Node, line: Line): bool =
  ## Whether a command changes this node: another file, such as a copy in
  ## config/replaced/, is not what the node runs on.
  if "session-dir" in line.opts:
    return false
  for file in line.opts.getOrDefault("file"):
    try:
      if not sameFile(file, n.session / "daemon-config.cbor"):
        return false
    except CatchableError:
      return false
  true

proc remark(text: string) =
  ## On stderr: the answer on stdout is `logosctl`'s alone.
  try:
    stderr.writeLine("lcn-node: " & text)
    stderr.flushFile()
  except IOError:
    discard

proc sayHowLong(n: Node, line: Line) =
  ## Before `logosctl` changes this node's policy or replaces its configuration: how
  ## long that holds.
  case line.path
  of "policy remove-rule":
    remark(
      "a rule that lcn-node or a line of config/" & OwnChangesName &
        " gives comes back at the next start: " &
        "take the line out too, or put one with --kind deny there"
    )
  of "policy replace", "daemon config set":
    let what = if line.path == "policy replace": "policy" else: "configuration"
    remark(
      "a change to the " & what &
        " holds until this node's next start or upgrade: lcn-node sets its own " &
        what & " then, with the lines of config/" & OwnChangesName &
        " and the deny rules that were added, and keeps the replaced one in config/" &
        ReplacedDir & "/"
    )
  of "config stage":
    remark(
      "this value lasts. When a start or an upgrade gives the module another configuration, " &
        "lcn-node writes your keys as a line into config/" & OwnChangesName
    )
  else:
    discard

proc runOwn(n: Node, args: seq[string], line: Line): seq[string] =
  ## [IMPL-DECISION G1426] `policy add-rule` and `daemon config module-config` with the
  ## names of config/own-changes, so that a line can be tried on the node first.
  ## Returns the words of the last command to run.
  var its = line
  var kept: seq[string]
  for name in ["timeout", "file"]:
    for value in line.opts.getOrDefault(name):
      kept.add("--" & name & "=" & value)
    its.opts.del(name)
  for name in ["json", "text", "merge-into-existing"]:
    if name in line.flags:
      kept.add("--" & name)
      its.flags.excl(name)
  installSignals()
  let held = configFrom(n.heldConfig(state = "nothing was changed")).valueOr:
    die("the session's configuration does not decode: " & error)
  let now = Side(paths: n.build.paths, instances: defaultInstanceNames())
  let names = namesIn(held, now, namesFor(now))
  let m = meaningOf(its, names)
  if m.faults.len > 0:
    for f in m.faults:
      remark(f)
    remark(
      "logosctl gets the command as you typed it. As a line of config/" & OwnChangesName &
        " it would stop the start"
    )
  for (was, present) in m.renamed:
    remark(was & " is " & present & " now")
  for note in m.notes:
    remark(note)
  if line.path == ModuleConfig:
    remark(
      "lcn-node sets its own configuration at the next start, and this setting is gone " &
        "then: write the command as a line into config/" & OwnChangesName & " to keep it"
    )
  elif m.kind == "deny":
    remark(
      "this node's next start or upgrade writes this rule into config/" & OwnChangesName &
        ", so it lasts" &
        (if m.faults.len > 0: "; it stops when no line can say the rule" else: "")
    )
  else:
    remark(
      "this rule holds until this node's next start or upgrade: write the command as a " &
        "line into config/" & OwnChangesName & " to keep it"
    )
  if m.faults.len > 0:
    return args
  for i in 0 ..< m.commands.high:
    let o = await(
      spawnChild(@[n.build.logosctl, "--session-dir", n.session] & m.commands[i] & kept),
      600_000,
      abortAt = 1,
    )
    if o.code != 0:
      stdout.write(o.output)
      stderr.write(o.errors)
      remark(
        (
          if i == 0: "no version has the rule"
          else: "only " & $i & " of " & $m.commands.len & " versions have the rule"
        ) & ". Run the command again when the cause is gone"
      )
      quit(if o.code > 0: o.code else: 1)
  m.commands[^1] & kept

proc withVersion(args: seq[string], line: Line): seq[string] =
  ## `args`, a call or a subscription, with the contract of `operatorsVersion`. One to
  ## another Runtime is left as it is: what its operator grants is not known here.
  if line.words.len < 3 or line.words[1] != BlockchainModule or "contract" in line.opts or
      "node" in line.opts:
    return args
  let contracts = moduleContracts(buildFromEnv().paths, whole = false).get(@[])
  let its =
    operatorsVersion(contracts, line.words[2], event = line.path == "subscribe")
  if its.isNone:
    return args
  remark("asks for " & its.get.called & ", since no --contract is given")
  args & ("--contract=" & hexOf(its.get.names.root))

proc cmdCtl(o: Opts) =
  var n = resolveNode(o, needBuild = false)
  if not fileExists(n.dir / JsonMarker):
    die(
      n.dir & " holds no " & JsonMarker & ": no node was made there (lcn-node" & n.dirArg &
        " makes one)"
    )
  let logosctl = envPath("LCN_NODE_LOGOSCTL")
  var args = o.rest
  # Read as `logosctl` reads it (`--file FILE`, `--file=FILE`); what it refuses changes
  # nothing.
  let line = parseLine(args)
  if line.isOk and n.onThisSession(line.get):
    if line.get.path in [AddRule, ModuleConfig]:
      n.build = buildFromEnv()
      args = n.runOwn(args, line.get)
    elif line.get.path in ["call", "subscribe"]:
      args = withVersion(args, line.get)
    else:
      n.sayHowLong(line.get)
  let argv = @[logosctl, "--session-dir", n.session] & args
  let cargv = allocCStringArray(argv)
  discard execv(cstring(logosctl), cargv)
  die("cannot run " & logosctl & ": " & $strerror(errno))

proc cmdChanges(o: Opts) =
  ## Checks config/own-changes as a start or an upgrade would, and says what each line
  ## gives. It sets nothing, and the node can run.
  let n = resolveNode(o)
  if classify(n.dir) != dsLater:
    die(
      n.dir & " holds no " & JsonMarker & ": no node was made there (lcn-node" & n.dirArg &
        " makes one)"
    )
  installSignals()
  const Nothing = "nothing was changed"
  # `logosctl state show` takes the session's lock for a moment, and a node that
  # another lcn-node starts just now would find it held.
  if not sessionHeld(n.session):
    discard lockLauncher(n.dir).valueOr:
      die(error & ": the node starts or stops just now. Run it again")
  let p = n.planUpgrade(Nothing)
  let own = n.ownOf(p.config.bytes, n.side(p.config.instances), p.held, p.transfers)
  if own.aborted:
    interrupted(Nothing)
  if own.file.isNone and own.faults.len == 0:
    say(
      "lcn-node: there is no " & n.ownPath &
        " yet. The next start makes it, with the format"
    )
  else:
    say("lcn-node: " & n.ownPath & ": " & plural(own.lines.len, "line"))
  if p.transfers.len > 0:
    say("  checked for this build, whose `upgrade` gives new names:")
    for t in p.transfers:
      say("    " & t.`from` & " -> " & t.to)
  let notes = own.notes & own.interfacesLeft(own.gave)
  for i, line in own.lines:
    say("line " & $line.number & ": " & said(line.text))
    let m = own.meanings[i]
    if line.taken:
      say(
        "  written by lcn-node: the " & (if m.kind.len > 0: "rule" else: "value") &
          " was set with logosctl"
      )
    for (was, present) in m.renamed:
      say("  " & was & " -> " & present)
    for note in m.unchecked & m.notes:
      say("  " & note)
    for (at, note) in notes:
      if at == i:
        say("  " & note)
    if i in own.controls:
      say("  gives control of the Runtime")
    if m.deliveryState or m.control:
      say("  can keep lcn-node from seeing that the node is ready: a start would stop")
  if own.faults.len > 0:
    die(
      own.faults.join("\n") &
        "\nThe next start or upgrade with this build stops there and changes nothing."
    )
  for x in n.movedAllows(own, p):
    say(x)
  if own.taken.len > 0:
    say("set with logosctl, and not in the file yet. The next start or upgrade writes:")
    let left = own.interfacesLeft(own.takenGave)
    for i, text in own.taken:
      say("  " & said(text))
      for (at, note) in left:
        if at == i:
          say("    " & note)
  for (name, keys) in own.older:
    say(
      "set on the running node, and in the file since then: " & name & ", " & keys.shown &
        ". The file's line holds from the next start or upgrade that changes " & name
    )
  for (name, keys) in own.unheard:
    say(n.withoutEffect(name, keys))
  for x in own.weak:
    say(x.name & " " & Weak)
  if own.unread.len > 0:
    say("what was set on the running node cannot be read now: " & own.unread)
  let hand = n.handChanges(p.held, own.bytes, p.config.bytes, own)
  if hand.known and hand.going.len > 0:
    say(
      "  " & countOf(hand.going, "of your own go$1 at the next start: not in the file")
    )
    say("  to keep one, put its line into config/" & OwnChangesName & ":")
    for x in n.asLines(hand.going, p.heldDc, n.side(p.config.instances)):
      say("    " & x)
  let present = own.lines.mapIt(it.text).toHashSet
  for l in ownLines(readOr(n.appliedPath, "")):
    if l.text notin present:
      say("taken out of the file, in force until the next start: " & said(l.text))
  quit(0)

proc cmdReset(o: Opts) =
  let n = resolveNode(o, needBuild = false)
  if not dirExists(n.dir):
    die(n.dir & " does not exist: nothing to reset")
  let st = classify(n.dir)
  if st notin {dsLater, dsUnfinished}:
    die(
      n.dir & " holds no lcn-node marker (" & JsonMarker & " or " & CreatingMarker &
        "): reset removes only what lcn-node made"
    )
  let fd = lockLauncher(n.dir).valueOr:
    die(error & ": stop it first")
  if sessionHeld(n.session):
    die("a node runs on " & n.session & ": stop it first (lcn-node" & n.dirArg & " stop)")
  say("lcn-node reset removes from " & n.dir & ":")
  say("  session/ (logosd's session: the node's chain and all module state),")
  say("  config/, logs/, " & JsonMarker & ", and the launcher's lock;")
  if fileExists(n.ownPath):
    let own = ownLines(readOr(n.ownPath, "")).len
    say(
      "  with config/ goes config/" & OwnChangesName & ", your own rules and settings (" &
        $own & " line" & (if own == 1: "" else: "s") & "): copy it first to keep them;"
    )
  say("  then the directory itself, if nothing else is left in it.")
  if not o.yes:
    try:
      stdout.write("Type reset to go on: ")
      stdout.flushFile()
    except IOError:
      discard
    var answer = ""
    try:
      answer = stdin.readLine()
    except CatchableError:
      discard
    if answer.strip != "reset":
      die("not confirmed: nothing was removed")
  removeEntries(n.dir, lockToo = true)
  discard posix.close(fd)
  var empty = true
  for kind, p in walkDir(n.dir):
    empty = false
  if empty:
    try:
      removeDir(n.dir)
      say("removed " & n.dir)
    except CatchableError as e:
      warn("the empty directory " & n.dir & " was kept: " & e.msg)
  else:
    say("removed lcn-node's entries; " & n.dir & " holds other files and is kept")

proc parseArgs(): Opts =
  result.startupTimeoutS = DefaultStartupTimeoutS
  result.network = npDevnet
  let args = commandLineParams()
  var i = 0
  while i < args.len:
    let a = args[i]
    if result.cmd == "ctl":
      result.rest.add(a)
      inc i
      continue
    if a == "-h" or a == "--help":
      say(Usage)
      quit(0)
    if a.startsWith("--"):
      let eq = a.find('=')
      let key = (if eq > 0: a[2 ..< eq] else: a[2 .. ^1])
      proc value(): string =
        if eq > 0:
          return a[eq + 1 .. ^1]
        if i + 1 >= args.len:
          die("--" & key & " needs a value")
        inc i
        args[i]
      proc number(lo, hi: int): int =
        let v = value()
        try:
          result = parseInt(v)
        except ValueError:
          die("--" & key & " takes a number, not " & v)
        if result < lo or result > hi:
          die("--" & key & " is " & $lo & " to " & $hi)
      case key
      of "data-dir":
        result.dataDir = value()
        if result.dataDir.len == 0:
          die("--data-dir needs a directory")
      of "network":
        result.network = parseNetwork(value())
        result.networkGiven = true
      of "startup-timeout":
        result.startupTimeoutS = number(1, 86_400)
      of "blockchain-port":
        result.port = number(1, 65_535)
      of "blend-port":
        result.blendPort = number(1, 65_535)
      of "metrics-port":
        result.metricsPort = number(1, 65_535)
      of "genesis":
        result.genesis = value()
        if result.genesis.len == 0:
          die("--genesis needs a file path")
      of "yes":
        if eq > 0:
          die("--yes takes no value")
        result.yes = true
      else:
        die("unknown option " & a & "\n" & Usage)
      result.given.add(key)
    elif result.cmd.len == 0:
      if a notin ["run", "upgrade", "stop", "ctl", "changes", "reset"]:
        die("unknown command " & a & "\n" & Usage)
      result.cmd = a
    else:
      die("unexpected argument " & a & "\n" & Usage)
    inc i
  if result.cmd.len == 0:
    result.cmd = "run"
  let allowed =
    case result.cmd
    of "run":
      @[
        "data-dir", "network", "startup-timeout", "blockchain-port", "blend-port",
        "metrics-port", "genesis",
      ]
    of "upgrade": @["data-dir", "network", "startup-timeout"]
    of "reset": @["data-dir", "network", "yes"]
    else: @["data-dir", "network"]
  for k in result.given:
    if k notin allowed:
      die("--" & k & " is not an option of " & result.cmd)
  if result.port > 0 and result.port == result.blendPort:
    die("--blockchain-port and --blend-port must differ")
  if result.metricsPort > 0 and
      (result.metricsPort == result.port or result.metricsPort == result.blendPort):
    die("--metrics-port must differ from --blockchain-port and --blend-port")

proc main() =
  dieName = "lcn-node"
  let o = parseArgs()
  try:
    case o.cmd
    of "run": cmdRun(o)
    of "upgrade": cmdUpgrade(o)
    of "stop": cmdStop(o)
    of "ctl": cmdCtl(o)
    of "changes": cmdChanges(o)
    of "reset": cmdReset(o)
    else: die(Usage)
  except CatchableError as e:
    die(e.msg)

main()
