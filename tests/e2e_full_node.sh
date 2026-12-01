#!/usr/bin/env bash
# Full 5-module E2E verification for lcn-node (Wave 4 Step N-6a):
#   Storage + LEZ RLN + RLN + Delivery + Blockchain under one logosd.
#
# Verifies:
#   1. First run startup: all 5 modules `ready`, delivery `node_state == "running"`,
#      and 6 Module Hosts running (5 modules + lcn_call).
#   2. Storage: 64 KiB upload/download byte-for-byte round-trip.
#   3. LEZ RLN: `wallet_status` succeeds offline (no external network).
#   4. RLN: `get_memberships` on devnet registry succeeds.
#   5. Delivery: `node_info` (`rln-mounted == true`, `peer-id`, loopback `multiaddrs`),
#      `subscribe`, and `send` (triggering `delivery -> rln` route).
#   6. Blockchain: `node_info`, `cryptarchia_info` (`height > 0`), `known_addresses`
#      (5 devnet addresses), `balance`, and `chain_progress` event subscription.
#   7. Routes: `route ls` confirms active `rln -> lez_rln` and `delivery -> rln` routes.
#   8. Loopback-only sockets: every bound/listening TCP/UDP socket is on loopback.
#   9. Graceful SIGINT stop (W3-S preparations, exit 0, 0 Module Hosts left).
#  10. Restart persistence: same keystore, storage CID still present, chain height >= H1,
#      all 5 modules resumed cleanly, and clean SIGINT stop.

set -euo pipefail

LN="${LCN_NODE_BIN:?set LCN_NODE_BIN to bin/lcn-node}"
WORK="${LCN_E2E_DIR:-/tmp/lcn/e2e}"
NODE_DIR="$WORK/node"
RLN_REG="logos:devnet:0000000000000000000000000000000000000000000000000000000000000001"
T0=$SECONDS

step() { printf '\n=== [+%ds] %s ===\n' "$((SECONDS - T0))" "$*"; }
die() { echo "E2E FAIL: $*" >&2; exit 1; }

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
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
  local ls_json states inst
  ls_json=$(ctl module ls)
  states=$(printf '%s' "$ls_json" | jq -r '.result.modules[] | "\(.instance)=\(.state)"' | tr '\n' ' ')
  echo "  module ls: $states"
  for inst in storage lez_rln rln delivery blockchain; do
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

# --- 1. Start fresh 5-module node ---------------------------------------------
step "1. Start 5-module lcn-node in fresh data directory ($NODE_DIR)"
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
[ "$hcount" -eq 6 ] || die "expected 6 Module Hosts (5 modules + lcn_call), got $hcount"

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

# --- 5. Delivery: node_info + subscribe + send (triggers delivery -> rln) -----
step "5. Delivery: node_info, subscribe, send"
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

# --- 6. Blockchain: node_info, height > 0, known_addresses, balance, events ---
step "6. Blockchain: node_info, cryptarchia_info (height > 0), wallet, chain_progress"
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

ev_count=$("$LN" --data-dir "$NODE_DIR" ctl --json --timeout 120000 \
  subscribe blockchain_module chain_progress --for 15s | wc -l | tr -d ' ')
echo "  chain_progress events in 15s: $ev_count"
[ "$ev_count" -gt 0 ] || die "received 0 chain_progress events in 15s"

# --- 7. Verify inter-module routes (rln -> lez_rln, delivery -> rln) ----------
step "7. Verify route ls: rln -> lez_rln and delivery -> rln"
found_rln_lez=0
found_del_rln=0
for i in $(seq 1 30); do
  routes_json=$(ctl route ls)
  if printf '%s' "$routes_json" | jq -e '.result.routes[] | select(.consumer.module_instance_id == "rln" and .instance == "lez_rln")' >/dev/null; then
    found_rln_lez=1
  fi
  if printf '%s' "$routes_json" | jq -e '.result.routes[] | select(.consumer.module_instance_id == "delivery" and .instance == "rln")' >/dev/null; then
    found_del_rln=1
  fi
  if [ "$found_rln_lez" -eq 1 ] && [ "$found_del_rln" -eq 1 ]; then
    break
  fi
  sleep 0.5
done
printf '%s\n' "$routes_json" | jq -r '.result.routes[] | "  \(.consumer.module_instance_id) -> \(.instance) (\(.module)) state=\(.state)"'
[ "$found_rln_lez" -eq 1 ] || die "route rln -> lez_rln not found in route ls"
[ "$found_del_rln" -eq 1 ] || die "route delivery -> rln not found in route ls"
echo "  verified both rln -> lez_rln and delivery -> rln routes"

# --- 8. Loopback-only socket check --------------------------------------------
step "8. Loopback-only socket check"
if [ "$(uname -s)" = "Linux" ] && command -v ss >/dev/null 2>&1; then
  tcp_out=$(ss -H -tln)
  udp_out=$(ss -H -uln)
  echo "  TCP LISTEN sockets:"
  printf '%s\n' "$tcp_out" | sed 's/^/    /'
  echo "  UDP sockets:"
  printf '%s\n' "$udp_out" | sed 's/^/    /'
  # Every TCP listener must be loopback-only (zero 0.0.0.0 / [::] listeners).
  bad_tcp=$(printf '%s\n' "$tcp_out" | awk '{print $4}' | grep -v -E '^(127\.0\.0\.1:|\[::1\]:|::1:)' || true)
  if [ -n "$bad_tcp" ]; then
    die "non-loopback TCP listener(s) bound: $bad_tcp"
  fi
  # Every configured service listener port must be bound to 127.0.0.1 (never 0.0.0.0).
  bc_port=$(jq -r .choices.blockchain_port "$NODE_DIR/lcn-node.json")
  del_tcp=$(printf '%s' "$maddrs" | sed -n 's|.*/ip4/127\.0\.0\.1/tcp/\([0-9][0-9]*\)/.*|\1|p')
  del_quic=$(printf '%s' "$maddrs" | sed -n 's|.*/ip4/127\.0\.0\.1/udp/\([0-9][0-9]*\)/quic-v1/.*|\1|p')
  printf '%s\n' "$udp_out" | awk '{print $4}' | grep -qx "127.0.0.1:${bc_port}" ||
    die "blockchain swarm UDP port $bc_port not bound on 127.0.0.1"
  [ -n "$del_tcp" ] && printf '%s\n' "$tcp_out" | awk '{print $4}' | grep -qx "127.0.0.1:${del_tcp}" ||
    die "delivery TCP port ${del_tcp:-?} not bound on 127.0.0.1"
  [ -n "$del_quic" ] && printf '%s\n' "$udp_out" | awk '{print $4}' | grep -qx "127.0.0.1:${del_quic}" ||
    die "delivery QUIC UDP port ${del_quic:-?} not bound on 127.0.0.1"
  echo "  verified: all TCP listeners and configured UDP service ports are loopback-only (127.0.0.1)"
else
  echo "  (non-Linux or ss unavailable; skipping ss socket check)"
fi

# --- 9. Graceful SIGINT stop (W3-S preparations, 0 Module Hosts left) ---------
step "9. Graceful SIGINT stop"
KS_HASH=$(sha256_file "$NODE_DIR/session/state/modules/blockchain/keystore.yaml")
H_BEFORE_STOP=$(ctl call blockchain_module cryptarchia_info | jq -r '.result.height')
stop_node "$OUT1"
grep -q -- "--- daemon stop --wait" "$OUT1" || die "expected W3-S daemon stop --wait in output"
! grep -q -- "--- storage.stop" "$OUT1" || die "manual storage.stop should not run under W3-S"
! grep -q "lcn-node: SIGTERM to logosd" "$OUT1" || die "unexpected SIGTERM escalation during clean stop"
echo "  stopped cleanly (exit 0, 0 Module Hosts, height=$H_BEFORE_STOP, keystore=$KS_HASH)"

# --- 10. Restart persistence --------------------------------------------------
step "10. Restart persistence on same data directory"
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

r=$(ctl call storage_module storage.download_init "cid=$CID" local=true)
[ "$(printf '%s' "$r" | jq -r .status)" = "ok" ] || die "storage lost CID $CID across restart: $r"

H_AFTER=$(ctl call blockchain_module cryptarchia_info | jq -r '.result.height')
echo "  restart height=$H_AFTER (before stop: $H_BEFORE_STOP)"
[ "$H_AFTER" -ge "$H_BEFORE_STOP" ] || die "chain height regressed across restart ($H_AFTER < $H_BEFORE_STOP)"

stop_node "$OUT2"
echo ""
echo "E2E_FULL_NODE_ALL_OK (total $((SECONDS - T0))s)"
