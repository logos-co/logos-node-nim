# run-desktop.sh (mobile plan M2.2, §5 steps 1-5 and 8): the driver of the desktop spike, sourced
# by nix/spike.nix's `spike-desktop` with these set:
#   SPIKE_HOST SPIKE_CONFIG PEER_CONFIG LOGOSCTL LOGOSD_PKG MODULE_HOST
#   STORAGE_PKG DELIVERY_PKG RLN_PKG OPENMETRICS_PKG FETCH_CDDL METRICS_CDDL   and W, a work dir.
#
# 1. The second node: logosd hosting delivery_module and storage_module (peer-config). Delivery's
#    QUIC address is read with `logosctl call delivery_module node_info field=multiaddrs`.
#    Storage's peer id, TCP address and SPR with `logosctl call storage_module debug`; then the
#    peer uploads a 32 MiB object of random bytes from its import root (`upload_file`), so the
#    object is on the peer only. sync/peer-storage gives the host the peer id, the address, the CID and the
#    file (which the spike reads only to compare what it fetched).
# 2. The spike's configuration, with delivery's address as its one static node and storage's
#    SPR as the spike storage's one bootstrap node (storage finds a manifest through the DHT
#    only; a direct connect alone does not put the peer in the DHT's table).
# 3. The peer subscribes to /lcn/m22/a2b/proto and streams message_received; once the host
#    wrote sync/subscribed, the peer sends on /lcn/m22/b2a/proto every 2 s, and once the
#    peer's stream shows one of the host's payloads it writes sync/peer-heard.
# 4. spike_host runs; then the peer is stopped.

mkdir -p "$W/sync"
peer="$W/peer"
ctl() { "$LOGOSCTL" --session-dir "$peer" --json --timeout 120000 "$@"; }
hex() { printf '%s' "$1" | od -An -tx1 | tr -d ' \n'; }

echo "== the second delivery node (logosd)"
# [G272; G560] The Linux build sandbox shows the store as owned by nobody. logosd refuses such a
# module_host, and logosctl such a logosd (a deployed one is root's or the user's). There the
# peer runs a copy of logosd's package, with logosctl beside logosd, as lcn-node's checks copy
# the Module Host.
owner=$(stat -L -c %u "$LOGOSCTL")
if [ "$owner" != 0 ] && [ "$owner" != "$(id -u)" ]; then
  echo "the store is owned by uid $owner here: the peer runs a copy of logosd's package"
  cp -r "$LOGOSD_PKG" "$W/logosd"
  chmod -R u+w "$W/logosd"
  cp "$LOGOSCTL" "$W/logosd/bin/logosctl"
  LOGOSCTL=$W/logosd/bin/logosctl
  MODULE_HOST=$W/logosd/libexec/logos-core/logos-module-host
fi
mkdir -p "$W/peer-files"
"$PEER_CONFIG" "$W/peer.cbor" "$DELIVERY_PKG" "$STORAGE_PKG" "$MODULE_HOST" "$FETCH_CDDL" \
  "$METRICS_CDDL" "$W/peer-files"
# The peer is a detached logosd: it is stopped however this run ends (on macOS a build runs
# without a sandbox that would end it).
stream=""
peer_stop() {
  [ -z "$stream" ] || kill "$stream" 2> /dev/null || true
  ctl daemon stop --wait > /dev/null 2>&1 || true
}
trap peer_stop EXIT
stop_run() { echo "$1"; peer_stop; trap - EXIT; }
# ctl_ok FILTER WHAT ARGS...: a logosctl call that must answer ok. The answer is shown through
# FILTER, or whole when it is not ok.
ctl_ok() {
  local filter=$1 what=$2 out
  shift 2
  out=$(ctl "$@" 2>&1)
  if [ "$(printf '%s' "$out" | jq -r '.status // empty' 2> /dev/null)" = ok ]; then
    printf '%s\n' "$out" | jq -c "$filter"
  else
    echo "$what failed: $out"
    return 1
  fi
}
# logosd takes an allow-all policy only in a development session.
ctl_ok '{status, development: .result.development}' "logosctl init" \
  init --development --config "@$W/peer.cbor" || { stop_run "the peer did not start"; return 1; }
ctl_ok '{status, pid: .result.pid}' "logosctl daemon start" \
  daemon start --wait-ready --log-level info || { stop_run "the peer did not start"; return 1; }
ctl_ok '{status, state: .result.state}' "logosctl module wait" \
  module wait delivery_module --state ready || { stop_run "the peer did not start"; return 1; }
for _ in $(seq 120); do
  state=$(ctl call delivery_module node_state | jq -r '.result.state // empty')
  [ "$state" = running ] && break
  sleep 0.5
done
echo "peer node_state: $state"
maddrs=$(ctl call delivery_module node_info field=multiaddrs | jq -r '.result.value')
peer_id=$(ctl call delivery_module node_info field=peer-id | jq -r '.result.value')
echo "peer multiaddrs: $maddrs"
echo "peer peer_id: $peer_id"
quic=$(printf '%s\n' "$maddrs" | grep -oE '/ip4/127\.0\.0\.1/udp/[0-9]+/quic-v1' | head -1)
[ -n "$quic" ] || { stop_run "the peer has no QUIC address"; return 1; }
static_node="$quic/p2p/$peer_id"
echo "the spike's delivery static node (QUIC only): $static_node"

echo "== the second storage node (the same logosd)"
ctl_ok '{status, state: .result.state}' "logosctl module wait storage_module" \
  module wait storage_module --state ready || { stop_run "the peer's storage did not start"; return 1; }
for _ in $(seq 240); do
  node=$(ctl call storage_module status | jq -r '.result.node // empty')
  [ "$node" = running ] && break
  sleep 0.5
done
echo "peer storage status: $(ctl call storage_module status | jq -c .result)"
debug=$(ctl call storage_module debug)
sp_id=$(printf '%s' "$debug" | jq -r '.result.peer_id // empty')
sp_addr=$(printf '%s' "$debug" | jq -r '.result.addrs[]?' | grep -E '^/ip4/127\.0\.0\.1/tcp/[0-9]+$' | head -1)
sp_spr=$(printf '%s' "$debug" | jq -r '.result.spr // empty')
echo "peer storage peer_id: $sp_id, addrs: $(printf '%s' "$debug" | jq -c '.result.addrs')"
[ -n "$sp_id" ] && [ -n "$sp_addr" ] || { stop_run "the peer's storage has no TCP address: $debug"; return 1; }
[ -n "$sp_spr" ] || { stop_run "the peer's storage has no SPR: $debug"; return 1; }
object="$W/peer-files/m22-object.bin"
head -c $((32 * 1024 * 1024)) /dev/urandom > "$object"
up=$(ctl call storage_module upload_file "path=$object")
cid=$(printf '%s' "$up" | jq -r '.result.cid // empty')
[ -n "$cid" ] || { stop_run "the peer's upload_file failed: $up"; return 1; }
echo "the peer uploaded $(wc -c < "$object" | tr -d ' ') bytes as $cid (on the peer only)"
printf '%s\n' "$sp_id" "$sp_addr" "$cid" "$object" > "$W/sync/peer-storage"

ctl call delivery_module subscribe content_topic=/lcn/m22/a2b/proto | jq -c .
"$LOGOSCTL" --session-dir "$peer" --json subscribe delivery_module message_received --for 600s \
  > "$W/peer-events.jsonl" 2> "$W/peer-events.err" &
stream=$!

echo "== the spike's configuration"
metrics_port=$("$SPIKE_CONFIG" "$W/spike.cbor" "$W/spike" "$static_node" \
  "$STORAGE_PKG" "$DELIVERY_PKG" "$RLN_PKG" "$OPENMETRICS_PKG" "$FETCH_CDDL" "$METRICS_CDDL" \
  "$sp_spr")
echo "app-config: $(wc -c < "$W/spike.cbor") bytes, openmetrics on 127.0.0.1:$metrics_port"

# The peer's side of the exchange, beside the host.
(
  for _ in $(seq 600); do [ -e "$W/sync/subscribed" ] && break; sleep 0.2; done
  n=0
  while [ ! -e "$W/sync/done" ] && [ $n -lt 90 ]; do
    printf 'm22-b2a-%02d' $n > "$W/b2a.bin"
    ctl call delivery_module send content_topic=/lcn/m22/b2a/proto "payload=@$W/b2a.bin" \
      >> "$W/peer-sends.jsonl" 2>&1 || true
    n=$((n + 1))
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      if [ ! -e "$W/sync/peer-heard" ] && grep -q "$(hex m22-a2b-)" "$W/peer-events.jsonl" 2>/dev/null; then
        touch "$W/sync/peer-heard"
      fi
      sleep 0.2
    done
  done
) &
side=$!

echo "== spike_host"
code=0
"$SPIKE_HOST" "$W/spike.cbor" "$W/sync" || code=$?
touch "$W/sync/done"
wait $side || true
echo "spike_host exit $code"

echo "== the peer's side"
echo "the peer's sends on /lcn/m22/b2a/proto: $(grep -c '"request_id"' "$W/peer-sends.jsonl" 2>/dev/null || true) accepted, $(grep -c '"failure"' "$W/peer-sends.jsonl" 2>/dev/null || true) refused (the first: $(grep -m1 '"failure"' "$W/peer-sends.jsonl" | jq -c .result.failure 2>/dev/null || true))"
heard=$(grep "$(hex m22-a2b-)" "$W/peer-events.jsonl" | head -1 || true)
if [ -n "$heard" ]; then
  echo "the peer heard on /lcn/m22/a2b/proto: $(printf '%s' "$heard" | cut -c1-400)"
else
  echo "the peer heard nothing from the host"
  code=1
fi
peer_stop
trap - EXIT
return $code
