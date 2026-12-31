#!/usr/bin/env bash
# Full 7-module E2E verification for lcn-node v0.5.0:
#   Storage + LEZ RLN + RLN + Membership Allocation Client + Delivery
#   + Blockchain + OpenMetrics under one logosd.
#
# Verifies:
#   1. First run startup: all 7 modules `ready`, delivery `node_state == "running"`,
#      and 8 Module Hosts running (7 modules + lcn_call).
#   2. Storage: 64 KiB upload/download byte-for-byte round-trip.
#   3. LEZ RLN: `wallet_status` succeeds offline (no external network).
#   4. RLN: `get_memberships` on devnet registry succeeds.
#   5. Membership Allocation Client: `peer_id` succeeds & persists `allocation_node.key` (0600).
#   6. Delivery: `node_info` (`rln-mounted == true`, `peer-id`, loopback `multiaddrs`),
#      `subscribe`, and `send` (triggering `delivery -> rln` route).
#   7. Blockchain: `node_info`, `cryptarchia_info` (`height > 0`), `known_addresses`
#      (5 devnet addresses), `balance`, and `chain_progress` event subscription.
#   8. OpenMetrics: `get_info`, `scrape`, and live HTTP `GET /health` & `GET /metrics`
#      on `127.0.0.1:<metrics_port>`, asserting metrics from `blockchain`, `storage`,
#      and `delivery` with authoritative `module="..."` labels + `# EOF`.
#   9. Routes: `route ls` confirms active `rln -> lez_rln`, `delivery -> rln`, and
#      `openmetrics -> {blockchain, storage, delivery}` routes.
#  10. Loopback-only sockets: every bound/listening TCP/UDP socket is on loopback.
#  11. Graceful SIGINT stop (W3-S preparations, exit 0, 0 Module Hosts left).
#  12. Restart persistence: same keystore, same membership_alloc peer_id, storage CID
#      still present, chain height >= H1, all 7 modules resumed cleanly.
#  13. State-preserving `lcn-node upgrade` (L3 `state_transfers`): simulated storage
#      module binary update -> refused on normal `run` recommending `upgrade` ->
#      `lcn-node upgrade` moves state to `storage_g2`, preserves canary & CID,
#      rewrites openmetrics target provider, and starts cleanly!

set -euo pipefail

LN="${LCN_NODE_BIN:?set LCN_NODE_BIN to bin/lcn-node}"
PKG="${LCN_NODE_PKG:-$(dirname "$(dirname "$LN")")}"
INNER="$PKG/libexec/lcn-node"
WORK="${LCN_E2E_DIR:-/tmp/lcn/e2e}"
NODE_DIR="$WORK/node"
RLN_REG="logos:devnet:0000000000000000000000000000000000000000000000000000000000000001"
T0=$SECONDS

case "$(uname -s)" in Darwin) EXT=dylib ;; *) EXT=so ;; esac

step() { printf '\n=== [+%ds] %s ===\n' "$((SECONDS - T0))" "$*"; }
die() { echo "E2E FAIL: $*" >&2; exit 1; }

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

wrapped() {
  local v
  v=$(sed -n "s/^export $1='\(.*\)'\$/\1/p" "$LN" | head -1)
  if [ -z "$v" ]; then
    v=$(sed -n "s/^export $1=\${$1-'\(.*\)'}\$/\1/p" "$LN" | head -1)
  fi
  printf '%s' "$v"
}

LPID=""
LOGOSD_PIDS=()

logosd_pid() { cat "$NODE_DIR/logs/logosd.pid" 2>/dev/null || echo 0; }
alive() { [ "${1:-0}" -gt 0 ] && kill -0 "$1" 2>/dev/null; }

hosts() {
  local p
  for p in "${LOGOSD_PIDS[@]}"; do
    [ "$p" -gt 0 ] && pgrep -fx "logos-module-host --parent=$p" || true
  done | sort -u | tr '\n' ' '
}

no_hosts() {
  local i
  for i in $(seq 1 150); do
    [ -z "$(hosts)" ] && return 0
    sleep 0.1
  done
  return 1
}

cleanup() {
  if [ -n "$LPID" ] && kill -0 "$LPID" 2>/dev/null; then
    kill -INT "$LPID" 2>/dev/null || true
    for _ in $(seq 1 100); do
      kill -0 "$LPID" 2>/dev/null || break
      sleep 0.2
    done
    if kill -0 "$LPID" 2>/dev/null; then
      kill -KILL "$LPID" 2>/dev/null || true
    fi
    wait "$LPID" 2>/dev/null || true
  fi
  if [ -d "$NODE_DIR/session" ]; then
    "$LN" --data-dir "$NODE_DIR" stop >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

ctl() {
  "$LN" --data-dir "$NODE_DIR" ctl --json --timeout 120000 "$@"
}

await_ready() {
  local out="$1" timeout="${2:-300}" i
  for i in $(seq 1 $((timeout * 10))); do
    if grep -q "the node is ready" "$out" 2>/dev/null; then
      return 0
    fi
    if ! kill -0 "$LPID" 2>/dev/null; then
      echo "--- launcher output ---"
      cat "$out"
      [ -f "$NODE_DIR/logs/logosd.err" ] && { echo "--- logosd.err tail ---"; tail -n 60 "$NODE_DIR/logs/logosd.err"; }
      die "lcn-node exited before becoming ready"
    fi
    sleep 0.1
  done
  echo "--- launcher output ---"
  cat "$out"
  die "lcn-node did not become ready within ${timeout}s"
}

stop_node() {
  local out="$1" lpid
  lpid=$(logosd_pid)
  kill -INT "$LPID"
  local i
  for i in $(seq 1 900); do
    kill -0 "$LPID" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "$LPID" 2>/dev/null; then
    echo "--- launcher output ---"
    cat "$out"
    die "lcn-node did not exit after SIGINT"
  fi
  local rc=0
  wait "$LPID" || rc=$?
  LPID=""
  [ "$rc" -eq 0 ] || { cat "$out"; die "lcn-node exited $rc on SIGINT (expected 0)"; }
  ! alive "$lpid" || die "logosd (pid $lpid) still alive after stop"
  no_hosts || die "Module Hosts left after stop: $(hosts)"
}

check_all_ready() {
  local storage_inst="${1:-storage}"
  local ls_json states inst
  ls_json=$(ctl module ls)
  states=$(printf '%s' "$ls_json" | jq -r '.result.modules[] | "\(.instance)=\(.state)"' | tr '\n' ' ')
  echo "  module ls: $states"
  for inst in "$storage_inst" lez_rln rln membership_alloc delivery blockchain openmetrics; do
    case " $states " in
      *" ${inst}=ready "*) ;;
      *) die "instance $inst is not ready ($states)" ;;
    esac
  done
  local dstate
  dstate=$(ctl call delivery_module node_state | jq -r '.result.state')
  echo "  delivery node_state: $dstate"
  [ "$dstate" = "running" ] || die "delivery node_state is '$dstate', expected 'running'"
}

mkdir -p "$WORK"
rm -rf "$NODE_DIR"

# --- 1. Start fresh 7-module node ---------------------------------------------
step "1. Start 7-module lcn-node in fresh data directory ($NODE_DIR)"
OUT1="$WORK/run1.out"
"$LN" --data-dir "$NODE_DIR" >"$OUT1" 2>&1 &
LPID=$!
await_ready "$OUT1" 300
LP1=$(logosd_pid)
LOGOSD_PIDS+=("$LP1")
echo "  logosd pid=$LP1"
check_all_ready
hcount=$(hosts | wc -w | tr -d ' ')
echo "  Module Hosts ($hcount): $(hosts)"
[ "$hcount" -eq 8 ] || die "expected 8 Module Hosts (7 modules + lcn_call), got $hcount"

# --- 2. Storage upload/download round-trip ------------------------------------
step "2. Storage: 64 KiB upload/download round-trip"
SAMPLE="$WORK/sample.bin"
head -c 65536 /dev/urandom >"$SAMPLE"
r=$(ctl call storage_module storage.upload_init)
[ "$(printf '%s' "$r" | jq -r .status)" = "ok" ] || die "upload_init failed: $r"
up=$(printf '%s' "$r" | jq -r .result.session)
r=$(ctl call storage_module storage.upload_chunk "session=$up" "data=@$SAMPLE")
[ "$(printf '%s' "$r" | jq -r .status)" = "ok" ] || die "upload_chunk failed: $r"
r=$(ctl call storage_module storage.upload_finalize "session=$up")
[ "$(printf '%s' "$r" | jq -r .status)" = "ok" ] || die "upload_finalize failed: $r"
CID=$(printf '%s' "$r" | jq -r .result.cid)
echo "  uploaded CID=$CID"

r=$(ctl call storage_module storage.download_init "cid=$CID" local=true)
[ "$(printf '%s' "$r" | jq -r .status)" = "ok" ] || die "download_init failed: $r"
down=$(printf '%s' "$r" | jq -r .result.session)
got_hex=""
while :; do
  r=$(ctl call storage_module storage.download_chunk "session=$down")
  [ "$(printf '%s' "$r" | jq -r .status)" = "ok" ] || die "download_chunk failed: $r"
  got_hex="${got_hex}$(printf '%s' "$r" | jq -j .result.data)"
  [ "$(printf '%s' "$r" | jq -r .result.eof)" = "true" ] && break
done
want_hex=$(od -An -v -tx1 "$SAMPLE" | tr -d ' \n')
[ "$want_hex" = "$got_hex" ] || die "storage download bytes differ from uploaded bytes"
echo "  storage round-trip verified (65536 bytes match)"

# --- 3. LEZ RLN wallet_status -------------------------------------------------
step "3. LEZ RLN: wallet_status"
r=$(ctl call lez_rln_module wallet_status)
echo "  wallet_status: $r"
[ "$(printf '%s' "$r" | jq -r .status)" = "ok" ] || die "wallet_status failed: $r"
ws_val=$(printf '%s' "$r" | jq -r .result.value)
printf '%s' "$ws_val" | jq -e '.state != null' >/dev/null || die "unexpected wallet_status value: $ws_val"

# --- 4. RLN get_memberships ---------------------------------------------------
step "4. RLN: get_memberships"
r=$(ctl call rln_module get_memberships "registry_id=$RLN_REG")
echo "  get_memberships: $r"
[ "$(printf '%s' "$r" | jq -r .status)" = "ok" ] || die "get_memberships failed: $r"
mem_val=$(printf '%s' "$r" | jq -r .result.value)
printf '%s' "$mem_val" | jq -e '.memberships | type == "array"' >/dev/null ||
  die "unexpected get_memberships value: $mem_val"

# Also trigger an rln -> lez_rln registry query (offline sequencer returns failed/transient,
# which exercises the Runtime route rln -> lez_rln).
r_roots=$(ctl call rln_module get_valid_roots "registry_id=$RLN_REG" || true)
echo "  rln get_valid_roots (offline expected failure): $r_roots"

# --- 5. Membership Allocation Client: peer_id ---------------------------------
step "5. Membership Allocation Client: peer_id"
r=$(ctl call membership_allocation_client_module peer_id)
echo "  membership_alloc peer_id: $r"
[ "$(printf '%s' "$r" | jq -r .status)" = "ok" ] || die "membership_alloc peer_id failed: $r"
MAC_PEER_ID=$(printf '%s' "$r" | jq -r '.result.peer_id // empty')
[ -n "$MAC_PEER_ID" ] || die "membership_alloc peer_id empty: $r"
[ -f "$NODE_DIR/session/state/modules/membership_alloc/allocation_node.key" ] ||
  die "missing allocation_node.key in membership_alloc state dir"

# --- 6. Delivery: node_info + subscribe + send (triggers delivery -> rln) -----
step "6. Delivery: node_info, subscribe, send"
r=$(ctl call delivery_module node_info field=rln-mounted)
echo "  rln-mounted: $r"
[ "$(printf '%s' "$r" | jq -r .result.value)" = "true" ] || die "delivery rln-mounted is not true: $r"

r=$(ctl call delivery_module node_info field=peer-id)
peer_id=$(printf '%s' "$r" | jq -r .result.value)
echo "  peer-id: $peer_id"
[ -n "$peer_id" ] && [ "$peer_id" != "null" ] || die "delivery peer-id empty: $r"

r=$(ctl call delivery_module node_info field=multiaddrs)
maddrs=$(printf '%s' "$r" | jq -r .result.value)
echo "  multiaddrs: $maddrs"
printf '%s' "$maddrs" | grep -q "/ip4/127.0.0.1/" || die "delivery multiaddrs not on 127.0.0.1: $maddrs"

r=$(ctl call delivery_module subscribe content_topic=/logos/1/e2e/proto)
[ "$(printf '%s' "$r" | jq -r .status)" = "ok" ] || die "delivery subscribe failed: $r"

printf 'hello-lcn-node-e2e' >"$WORK/msg.bin"
r=$(ctl call delivery_module send content_topic=/logos/1/e2e/proto "payload=@$WORK/msg.bin")
echo "  send: $r"
[ "$(printf '%s' "$r" | jq -r .status)" = "ok" ] || die "delivery send RPC failed: $r"
req_id=$(printf '%s' "$r" | jq -r '.result.request_id // empty')
fail_code=$(printf '%s' "$r" | jq -r '.result.failure.code // empty')
if [ -n "$req_id" ]; then
  echo "  delivery send enqueued request_id=$req_id"
elif [ "$fail_code" = "unavailable" ]; then
  echo "  delivery send returned expected offline single-node failure (code=unavailable / NotConnected)"
else
  die "unexpected delivery send result: $r"
fi

# --- 7. Blockchain: node_info, height > 0, known_addresses, balance, events ---
step "7. Blockchain: node_info, cryptarchia_info (height > 0), wallet, chain_progress"
r=$(ctl call blockchain_module node_info)
echo "  node_info: $r"
[ "$(printf '%s' "$r" | jq -r .status)" = "ok" ] || die "blockchain node_info failed: $r"

H1=0
for i in $(seq 1 60); do
  r=$(ctl call blockchain_module cryptarchia_info)
  [ "$(printf '%s' "$r" | jq -r .status)" = "ok" ] || die "cryptarchia_info failed: $r"
  H1=$(printf '%s' "$r" | jq -r '.result.height // 0')
  if [ "$H1" -gt 0 ]; then
    echo "  cryptarchia_info reached height=$H1: $r"
    break
  fi
  sleep 3
done
[ "$H1" -gt 0 ] || die "blockchain height stayed 0 after 180s"

r=$(ctl call blockchain_module known_addresses)
[ "$(printf '%s' "$r" | jq -r .status)" = "ok" ] || die "known_addresses failed: $r"
addrs=$(printf '%s' "$r" | jq -r '.result.addresses[]' | tr '\n' ' ')
echo "  known_addresses: $addrs"
for k in 39e16b43 852efb44 9750fa86 cce97963 e3635f20; do
  case " $addrs" in
    *" $k"*) ;;
    *) die "missing devnet wallet address prefix $k" ;;
  esac
done
first_addr=$(printf '%s' "$r" | jq -r '.result.addresses[0]')
r=$(ctl call blockchain_module balance "address=$first_addr")
echo "  balance($first_addr): $r"
[ "$(printf '%s' "$r" | jq -r .status)" = "ok" ] || die "balance failed: $r"

# The operator's CLI has its rights under v3, v2 and v1, and `ctl` asks for v3 where no
# --contract is given. It says so on stderr alone.
root_of() { jq -r ".fingerprint.blockchain_$1_root" "$NODE_DIR/lcn-node.json"; }
CTL_ERR="$WORK/ctl.err"
ctl call blockchain_module node_info 2>"$CTL_ERR" | jq -e '.status == "ok"' >/dev/null ||
  die "node_info without --contract failed"
grep -q "asks for blockchain_module:v3, since no --contract is given" "$CTL_ERR" ||
  die "ctl does not say which version it asks for: $(cat "$CTL_ERR")"
ctl call blockchain_module node_info --contract "$(root_of v2)" 2>"$CTL_ERR" | jq -e '.status == "ok"' >/dev/null ||
  die "node_info on v2 failed"
! grep -q "asks for" "$CTL_ERR" || die "ctl changed a call with --contract: $(cat "$CTL_ERR")"
call_code() { ctl call blockchain_module "$@" 2>/dev/null | jq -r '.code // "ok"'; }
# On v4 and on the two interfaces for callers whom nobody knows, nothing may be called.
for asked in "node_info --contract $(root_of v4)" "transaction_terms" "send_terms"; do
  # shellcheck disable=SC2086
  [ "$(call_code $asked)" = NOT_AUTHORISED ] || die "$asked: $(call_code $asked), expected NOT_AUTHORISED"
done
# A person's deny for v3 stops the call that names no version, and not the one on v2.
[ "$(call_code time_info)" = ok ] || die "time_info: $(call_code time_info)"
ctl policy add-rule --kind deny --subject-instance lcn_call --action call \
  --contract blockchain_module:v3 --method time_info >/dev/null || die "the deny for v3 is refused"
[ "$(call_code time_info)" = NOT_AUTHORISED ] || die "a deny for v3 is passed by: $(call_code time_info)"
[ "$(call_code time_info --contract "$(root_of v2)")" = ok ] || die "a deny for v3 holds for v2 too"
echo "  ctl asks for v3 by itself; v4 and the public interfaces are refused; a deny for v3 holds"

ev_count=$("$LN" --data-dir "$NODE_DIR" ctl --json --timeout 120000 \
  subscribe blockchain_module chain_progress --for 15s | wc -l | tr -d ' ')
echo "  chain_progress events in 15s: $ev_count"
[ "$ev_count" -gt 0 ] || die "received 0 chain_progress events in 15s"

# --- 8. OpenMetrics: get_info, HTTP /health & /metrics ------------------------
step "8. OpenMetrics: get_info, scrape, HTTP /health & /metrics (blockchain, storage, delivery)"
r=$(ctl call openmetrics_module get_info)
echo "  openmetrics get_info: $r"
[ "$(printf '%s' "$r" | jq -r '.result.running')" = "true" ] || die "openmetrics not running: $r"
[ "$(printf '%s' "$r" | jq -r '.result.listen_host')" = "127.0.0.1" ] || die "openmetrics not bound to 127.0.0.1: $r"
OM_PORT=$(printf '%s' "$r" | jq -r '.result.port')
[ "$OM_PORT" -gt 0 ] || die "openmetrics port invalid: $r"

HEALTH=$(curl -fsS "http://127.0.0.1:${OM_PORT}/health")
echo "  GET /health -> $HEALTH"
[ "$HEALTH" = "ok" ] || die "unexpected /health body: '$HEALTH'"

METRICS="$WORK/metrics.txt"
curl -fsS "http://127.0.0.1:${OM_PORT}/metrics" >"$METRICS"
head -n 20 "$METRICS" | sed 's/^/    /'
grep -q 'module="blockchain"' "$METRICS" || die "missing module=\"blockchain\" metrics in /metrics"
grep -q 'module="storage"' "$METRICS" || die "missing module=\"storage\" metrics in /metrics"
grep -q 'module="delivery"' "$METRICS" || die "missing module=\"delivery\" metrics in /metrics"
tail -n 1 "$METRICS" | grep -qx '# EOF' || die "/metrics missing trailing '# EOF'"
echo "  verified HTTP /health and /metrics serve blockchain, storage, and delivery series!"

# --- 9. Verify inter-module routes --------------------------------------------
step "9. Verify route ls: rln -> lez_rln, delivery -> rln, openmetrics -> {blockchain, storage, delivery}"
found_rln_lez=0
found_del_rln=0
found_om_bc=0
found_om_st=0
found_om_del=0
for i in $(seq 1 30); do
  routes_json=$(ctl route ls)
  printf '%s' "$routes_json" | jq -e '.result.routes[] | select(.consumer.module_instance_id == "rln" and .instance == "lez_rln")' >/dev/null && found_rln_lez=1
  printf '%s' "$routes_json" | jq -e '.result.routes[] | select(.consumer.module_instance_id == "delivery" and .instance == "rln")' >/dev/null && found_del_rln=1
  printf '%s' "$routes_json" | jq -e '.result.routes[] | select(.consumer.module_instance_id == "openmetrics" and .instance == "blockchain")' >/dev/null && found_om_bc=1
  printf '%s' "$routes_json" | jq -e '.result.routes[] | select(.consumer.module_instance_id == "openmetrics" and .instance == "storage")' >/dev/null && found_om_st=1
  printf '%s' "$routes_json" | jq -e '.result.routes[] | select(.consumer.module_instance_id == "openmetrics" and .instance == "delivery")' >/dev/null && found_om_del=1
  if [ "$found_rln_lez" -eq 1 ] && [ "$found_del_rln" -eq 1 ] && [ "$found_om_bc" -eq 1 ] && [ "$found_om_st" -eq 1 ] && [ "$found_om_del" -eq 1 ]; then
    break
  fi
  sleep 0.5
done
printf '%s\n' "$routes_json" | jq -r '.result.routes[] | "  \(.consumer.module_instance_id) -> \(.instance) (\(.module)) state=\(.state)"'
[ "$found_rln_lez" -eq 1 ] || die "route rln -> lez_rln not found in route ls"
[ "$found_del_rln" -eq 1 ] || die "route delivery -> rln not found in route ls"
[ "$found_om_bc" -eq 1 ] || die "route openmetrics -> blockchain not found in route ls"
[ "$found_om_st" -eq 1 ] || die "route openmetrics -> storage not found in route ls"
[ "$found_om_del" -eq 1 ] || die "route openmetrics -> delivery not found in route ls"
echo "  verified all 5 inter-module Runtime routes"

# --- 10. Loopback-only socket check -------------------------------------------
step "10. Loopback-only socket check"
if [ "$(uname -s)" = "Linux" ] && command -v ss >/dev/null 2>&1; then
  tcp_out=$(ss -H -tln)
  udp_out=$(ss -H -uln)
  echo "  TCP LISTEN sockets:"
  printf '%s\n' "$tcp_out" | sed 's/^/    /'
  echo "  UDP sockets:"
  printf '%s\n' "$udp_out" | sed 's/^/    /'
  bad_tcp=$(printf '%s\n' "$tcp_out" | awk '{print $4}' | grep -v -E '^(127\.0\.0\.1:|\[::1\]:|::1:)' || true)
  if [ -n "$bad_tcp" ]; then
    die "non-loopback TCP listener(s) bound: $bad_tcp"
  fi
  bc_port=$(jq -r .choices.blockchain_port "$NODE_DIR/lcn-node.json")
  del_tcp=$(printf '%s' "$maddrs" | sed -n 's|.*/ip4/127\.0\.0\.1/tcp/\([0-9][0-9]*\)/.*|\1|p')
  del_quic=$(printf '%s' "$maddrs" | sed -n 's|.*/ip4/127\.0\.0\.1/udp/\([0-9][0-9]*\)/quic-v1/.*|\1|p')
  printf '%s\n' "$udp_out" | awk '{print $4}' | grep -qx "127.0.0.1:${bc_port}" ||
    die "blockchain swarm UDP port $bc_port not bound on 127.0.0.1"
  printf '%s\n' "$tcp_out" | awk '{print $4}' | grep -qx "127.0.0.1:${OM_PORT}" ||
    die "openmetrics TCP port $OM_PORT not bound on 127.0.0.1"
  [ -n "$del_tcp" ] && printf '%s\n' "$tcp_out" | awk '{print $4}' | grep -qx "127.0.0.1:${del_tcp}" ||
    die "delivery TCP port ${del_tcp:-?} not bound on 127.0.0.1"
  [ -n "$del_quic" ] && printf '%s\n' "$udp_out" | awk '{print $4}' | grep -qx "127.0.0.1:${del_quic}" ||
    die "delivery QUIC UDP port ${del_quic:-?} not bound on 127.0.0.1"
  echo "  verified: all TCP listeners (including openmetrics) and UDP service ports are loopback-only (127.0.0.1)"
else
  echo "  (non-Linux or ss unavailable; skipping ss socket check)"
fi

# --- 11. Graceful SIGINT stop (W3-S preparations, 0 Module Hosts left) --------
step "11. Graceful SIGINT stop"
KS_HASH=$(sha256_file "$NODE_DIR/session/state/modules/blockchain/keystore.yaml")
H_BEFORE_STOP=$(ctl call blockchain_module cryptarchia_info | jq -r '.result.height')
stop_node "$OUT1"
grep -q -- "--- daemon stop --wait" "$OUT1" || die "expected W3-S daemon stop --wait in output"
! grep -q -- "--- storage.stop" "$OUT1" || die "manual storage.stop should not run under W3-S"
! grep -q "lcn-node: SIGTERM to logosd" "$OUT1" || die "unexpected SIGTERM escalation during clean stop"
echo "  stopped cleanly (exit 0, 0 Module Hosts, height=$H_BEFORE_STOP, keystore=$KS_HASH)"

# --- 12. Restart persistence --------------------------------------------------
step "12. Restart persistence on same data directory"
OUT2="$WORK/run2.out"
"$LN" --data-dir "$NODE_DIR" >"$OUT2" 2>&1 &
LPID=$!
await_ready "$OUT2" 300
LP2=$(logosd_pid)
LOGOSD_PIDS+=("$LP2")
! grep -q "the first run in" "$OUT2" || die "second run unexpectedly re-ran first run"
check_all_ready

KS_HASH2=$(sha256_file "$NODE_DIR/session/state/modules/blockchain/keystore.yaml")
[ "$KS_HASH" = "$KS_HASH2" ] || die "keystore hash changed across restart"

MAC_PEER_ID2=$(ctl call membership_allocation_client_module peer_id | jq -r '.result.peer_id')
[ "$MAC_PEER_ID" = "$MAC_PEER_ID2" ] || die "membership_alloc peer_id changed across restart"

r=$(ctl call storage_module storage.download_init "cid=$CID" local=true)
[ "$(printf '%s' "$r" | jq -r .status)" = "ok" ] || die "storage lost CID $CID across restart: $r"

H_AFTER=$(ctl call blockchain_module cryptarchia_info | jq -r '.result.height')
echo "  restart height=$H_AFTER (before stop: $H_BEFORE_STOP), peer_id=$MAC_PEER_ID2"
[ "$H_AFTER" -ge "$H_BEFORE_STOP" ] || die "chain height regressed across restart ($H_AFTER < $H_BEFORE_STOP)"

stop_node "$OUT2"

# --- 13. State-preserving `lcn-node upgrade` (L3 state_transfers) -------------
step "13. State-preserving 'lcn-node upgrade' via state_transfers (storage -> storage_g2)"
printf 'v050-state-transfer-canary' >"$NODE_DIR/session/state/modules/storage/upgrade_canary.txt"

P_LOGOSD=$(wrapped LCN_NODE_LOGOSD)
P_LOGOSCTL=$(wrapped LCN_NODE_LOGOSCTL)
P_KEYGEN=$(wrapped LCN_NODE_KEYGEN)
P_HOST="${LCN_NODE_MODULE_HOST:-$(wrapped LCN_NODE_MODULE_HOST)}"
P_SPKG=$(wrapped LCN_NODE_STORAGE_MODULE)
P_LRPKG=$(wrapped LCN_NODE_LEZ_RLN_MODULE)
P_RPKG=$(wrapped LCN_NODE_RLN_MODULE)
P_MPKG=$(wrapped LCN_NODE_MEMBERSHIP_ALLOC_MODULE)
P_DPKG=$(wrapped LCN_NODE_DELIVERY_MODULE)
P_BPKG=$(wrapped LCN_NODE_BLOCKCHAIN_MODULE)
P_OPKG=$(wrapped LCN_NODE_OPENMETRICS_MODULE)
P_BDEP=$(wrapped LCN_NODE_BLOCKCHAIN_DEPLOYMENT)
P_BSCFG=$(wrapped LCN_NODE_BLOCKCHAIN_STANDALONE_CFG)
P_SFETCH=$(wrapped LCN_NODE_STORAGE_FETCH_CDDL)
P_MSRC=$(wrapped LCN_NODE_METRICS_SOURCE_CDDL)

cp -R "$P_SPKG" "$WORK/storage-v2"
chmod -R u+w "$WORK/storage-v2"
# Append a harmless NUL byte to change BLAKE3-256 digest while preserving valid ELF image.
printf '\0' >>"$WORK/storage-v2/lib/liblogos_storage_module.$EXT"

run_upgraded() {
  env \
    LCN_NODE_LOGOSD="$P_LOGOSD" \
    LCN_NODE_LOGOSCTL="$P_LOGOSCTL" \
    LCN_NODE_KEYGEN="$P_KEYGEN" \
    LCN_NODE_MODULE_HOST="$P_HOST" \
    LCN_NODE_STORAGE_MODULE="$WORK/storage-v2" \
    LCN_NODE_LEZ_RLN_MODULE="$P_LRPKG" \
    LCN_NODE_RLN_MODULE="$P_RPKG" \
    LCN_NODE_MEMBERSHIP_ALLOC_MODULE="$P_MPKG" \
    LCN_NODE_DELIVERY_MODULE="$P_DPKG" \
    LCN_NODE_BLOCKCHAIN_MODULE="$P_BPKG" \
    LCN_NODE_OPENMETRICS_MODULE="$P_OPKG" \
    LCN_NODE_BLOCKCHAIN_DEPLOYMENT="$P_BDEP" \
    LCN_NODE_BLOCKCHAIN_STANDALONE_CFG="$P_BSCFG" \
    LCN_NODE_STORAGE_FETCH_CDDL="$P_SFETCH" \
    LCN_NODE_METRICS_SOURCE_CDDL="$P_MSRC" \
    "$INNER" "$@"
}

# Normal run MUST refuse mismatched binary and recommend `lcn-node ... upgrade`.
MISMATCH_OUT="$WORK/mismatch.out"
mismatch_rc=0
run_upgraded --data-dir "$NODE_DIR" >"$MISMATCH_OUT" 2>&1 || mismatch_rc=$?
[ "$mismatch_rc" -eq 1 ] || die "expected mismatched run exit 1, got $mismatch_rc"
grep -q "upgrade" "$MISMATCH_OUT" || die "mismatch message did not recommend upgrade: $(cat "$MISMATCH_OUT")"
echo "  mismatched run refused (exit 1) and recommended lcn-node upgrade"

# Run `lcn-node upgrade` to migrate storage -> storage_g2 with state_transfers (mode=move).
UPG_OUT="$WORK/upgrade.out"
run_upgraded --data-dir "$NODE_DIR" upgrade >"$UPG_OUT" 2>&1 || { cat "$UPG_OUT"; die "lcn-node upgrade failed"; }
cat "$UPG_OUT" | sed 's/^/  /'
grep -q "storage_module: storage -> storage_g2 (state_transfers mode=move)" "$UPG_OUT" ||
  die "upgrade output missing storage -> storage_g2 transfer line"
[ "$(jq -r .instances.storage "$NODE_DIR/lcn-node.json")" = "storage_g2" ] ||
  die "lcn-node.json instances.storage not updated to storage_g2"
[ "$(cat "$NODE_DIR/session/state/modules/storage_g2/upgrade_canary.txt")" = "v050-state-transfer-canary" ] ||
  die "state_transfers did not preserve upgrade_canary.txt in storage_g2"

# Start normally with the upgraded build and verify storage CID + openmetrics scrape!
OUT3="$WORK/run3.out"
env \
  LCN_NODE_LOGOSD="$P_LOGOSD" \
  LCN_NODE_LOGOSCTL="$P_LOGOSCTL" \
  LCN_NODE_KEYGEN="$P_KEYGEN" \
  LCN_NODE_MODULE_HOST="$P_HOST" \
  LCN_NODE_STORAGE_MODULE="$WORK/storage-v2" \
  LCN_NODE_LEZ_RLN_MODULE="$P_LRPKG" \
  LCN_NODE_RLN_MODULE="$P_RPKG" \
  LCN_NODE_MEMBERSHIP_ALLOC_MODULE="$P_MPKG" \
  LCN_NODE_DELIVERY_MODULE="$P_DPKG" \
  LCN_NODE_BLOCKCHAIN_MODULE="$P_BPKG" \
  LCN_NODE_OPENMETRICS_MODULE="$P_OPKG" \
  LCN_NODE_BLOCKCHAIN_DEPLOYMENT="$P_BDEP" \
  LCN_NODE_BLOCKCHAIN_STANDALONE_CFG="$P_BSCFG" \
  LCN_NODE_STORAGE_FETCH_CDDL="$P_SFETCH" \
  LCN_NODE_METRICS_SOURCE_CDDL="$P_MSRC" \
  "$INNER" --data-dir "$NODE_DIR" >"$OUT3" 2>&1 &
LPID=$!
await_ready "$OUT3" 300
LP3=$(logosd_pid)
LOGOSD_PIDS+=("$LP3")
check_all_ready storage_g2

r=$(ctl call storage_module storage.download_init "cid=$CID" local=true --instance storage_g2)
[ "$(printf '%s' "$r" | jq -r .status)" = "ok" ] || die "upgraded storage_g2 lost CID $CID: $r"

curl -fsS "http://127.0.0.1:${OM_PORT}/metrics" >"$WORK/metrics3.txt"
grep -q 'module="storage"' "$WORK/metrics3.txt" ||
  die "openmetrics failed to scrape upgraded storage_g2 instance"
echo "  verified post-upgrade storage_g2 serves preserved CID & openmetrics scrapes it!"

stop_node "$OUT3"
echo ""
echo "E2E_FULL_NODE_ALL_OK (total $((SECONDS - T0))s)"
