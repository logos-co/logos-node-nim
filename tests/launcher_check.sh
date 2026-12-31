#!/usr/bin/env bash
# Ported 29-case launcher lifecycle check suite for lcn-node L3
# (7 modules: storage, lez_rln, rln, membership_alloc, delivery, blockchain, openmetrics;
# W3-S orchestrated stop + state-preserving `lcn-node upgrade`).
#
# Environment:
#   LCN_NODE_PKG   path to built lcn-node package (contains bin/lcn-node, libexec/lcn-node)
#   LCN_CHECK_DIR  short working directory for test data dirs (default: /tmp/lcn/lc)

set -u

PKG="${LCN_NODE_PKG:?set LCN_NODE_PKG to built lcn-node package}"
LC="${LCN_CHECK_DIR:-/tmp/lcn/lc}"
LN="$PKG/bin/lcn-node"
INNER="$PKG/libexec/lcn-node"
RLN_REG="logos:devnet:0000000000000000000000000000000000000000000000000000000000000001"
T0=$SECONDS

step() { printf '\n--- [+%ds] %s ---\n' "$((SECONDS - T0))" "$*"; }
die() { echo "launcher_check: $*" >&2; exit 1; }

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

[ -x "$LN" ] || die "missing $LN"
[ -x "$INNER" ] || die "missing $INNER"
[ -e "$LC" ] && die "$LC exists: remove it first"
mkdir -p "$LC/runs"

# Extract wrapped env values from bin/lcn-node (handles both --set and --set-default).
wrapped() {
  local v
  v=$(sed -n "s/^export $1='\(.*\)'\$/\1/p" "$LN" | head -1)
  if [ -z "$v" ]; then
    v=$(sed -n "s/^export $1=\${$1-'\(.*\)'}\$/\1/p" "$LN" | head -1)
  fi
  printf '%s' "$v"
}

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

for v in P_LOGOSD P_LOGOSCTL P_KEYGEN P_HOST P_SPKG P_LRPKG P_RPKG P_MPKG P_DPKG P_BPKG P_OPKG P_BDEP P_BSCFG P_SFETCH P_MSRC; do
  [ -n "${!v}" ] || die "wrapper $LN missing ${v}"
  echo "$v=${!v}"
done

case "$(uname -s)" in Darwin) LIMIT=75; EXT=dylib ;; *) LIMIT=79; EXT=so ;; esac
probe=$LC/d1/session
[ ${#probe} -le $LIMIT ] ||
  die "$probe is ${#probe} bytes, over $LIMIT: set LCN_CHECK_DIR to a shorter path"

# A check that fails records it and the next one runs.
set +e

declare -a RESULT
pass() { RESULT[$1]="pass"; echo "CHECK $1 PASS: $2"; }
fail() { RESULT[$1]="FAIL: $2"; echo "CHECK $1 FAIL: $2"; }

RUNS=0
LPID=""
CUR=""
newout() {
  RUNS=$((RUNS + 1))
  LOUT=$LC/runs/$(printf %02d $RUNS)-$1.out
}

launch() {
  local name=$1 dir=$2
  shift 2
  CUR=$dir
  newout "$name"
  echo "  [run] lcn-node --data-dir $dir $* > $LOUT"
  "$LN" --data-dir "$dir" "$@" >"$LOUT" 2>&1 &
  LPID=$!
}

launch_inner() {
  local name=$1 dir=$2 vars=$3
  shift 3
  CUR=$dir
  newout "$name"
  echo "  [run] $vars libexec/lcn-node --data-dir $dir $* > $LOUT"
  # shellcheck disable=SC2086
  env \
    LCN_NODE_LOGOSD="$P_LOGOSD" \
    LCN_NODE_LOGOSCTL="$P_LOGOSCTL" \
    LCN_NODE_KEYGEN="$P_KEYGEN" \
    LCN_NODE_MODULE_HOST="$P_HOST" \
    LCN_NODE_STORAGE_MODULE="$P_SPKG" \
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
    $vars "$INNER" --data-dir "$dir" "$@" >"$LOUT" 2>&1 &
  LPID=$!
}

await_line() {
  local i
  for i in $(seq 1 $(($2 * 10))); do
    grep -q -- "$1" "$LOUT" && return 0
    kill -0 "$LPID" 2>/dev/null || break
    sleep 0.1
  done
  grep -q -- "$1" "$LOUT"
}

await_exit() {
  local i
  for i in $(seq 1 $(($1 * 10))); do
    kill -0 "$LPID" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "$LPID" 2>/dev/null; then
    LCODE=running
    return 1
  fi
  wait "$LPID"
  LCODE=$?
  LPID=""
  return 0
}

logosd_pid() { cat "$1/logs/logosd.pid" 2>/dev/null || echo 0; }
alive() { [ "${1:-0}" -gt 0 ] && kill -0 "$1" 2>/dev/null; }

note_logosd() {
  local p
  p=$(logosd_pid "$CUR")
  [ "$p" -gt 0 ] && echo "$p" >>"$LC/logosd-pids"
  return 0
}

ready() {
  local r=0
  await_line "the node is ready" "${1:-600}" || r=1
  note_logosd
  return $r
}

stop_run() {
  [ -n "$LPID" ] || return 0
  kill -INT "$LPID" 2>/dev/null || true
  await_exit 180
}

leftover() {
  if [ -n "$LPID" ] && kill -0 "$LPID" 2>/dev/null; then
    stop_run || { kill -KILL "$LPID" 2>/dev/null || true; wait "$LPID" 2>/dev/null || true; }
  fi
  LPID=""
  local d
  for d in "$LC"/d*; do
    [ -d "$d/session" ] && "$LN" --data-dir "$d" stop >/dev/null 2>&1 || true
  done
}
trap leftover EXIT

hosts() {
  local p
  [ -s "$LC/logosd-pids" ] || return 0
  for p in $(sort -u "$LC/logosd-pids"); do
    pgrep -fx "logos-module-host --parent=$p" || true
  done | tr '\n' ' '
}

no_hosts() {
  local i
  for i in $(seq 1 150); do
    [ -z "$(hosts)" ] && return 0
    sleep 0.1
  done
  return 1
}

lj() { "$LN" --data-dir "$1" ctl --json --timeout 120000 "${@:2}"; }
states() {
  lj "$1" module ls | jq -r '.result.modules[] | "\(.instance)=\(.state)"' | tr '\n' ' '
}

all_ready() {
  local s inst ds
  s=$(states "$1")
  for inst in storage lez_rln rln membership_alloc delivery blockchain openmetrics; do
    case " $s " in *" ${inst}=ready "*) ;; *) return 1 ;; esac
  done
  ds=$(lj "$1" call delivery_module node_state | jq -r .result.state)
  [ "$ds" = "running" ]
}

ksum() {
  local f="$1/session/state/modules/${2:-blockchain}/keystore.yaml"
  [ -f "$f" ] && sha256_file "$f"
}

height() { lj "$1" call blockchain_module cryptarchia_info | jq -r '.result.height'; }

rises() {
  local h1 h2 i
  h1=$(height "$1")
  for i in $(seq 1 36); do
    sleep 5
    h2=$(height "$1")
    [ "$h2" -gt "$h1" ] && return 0
  done
  return 1
}

devnet_keys() {
  local a k
  a=$(lj "$1" call blockchain_module known_addresses | jq -r '.result.addresses[]' | tr '\n' ' ')
  for k in 39e16b43 852efb44 9750fa86 cce97963 e3635f20; do
    case " $a" in *" $k"*) ;; *) return 1 ;; esac
  done
}

run_ready() {
  launch "$1" "$2"
  ready || { echo "  not ready: $(tail -5 "$LOUT")"; leftover; return 1; }
  stop_run || return 1
  [ "$LCODE" = 0 ] && no_hosts
}

D1=$LC/d1
D9=$LC/d9

# --- 1. First run -------------------------------------------------------------
step "check 1: the first run in a fresh data directory"
launch first "$D1"
# rln, lez_rln and membership_alloc are built with panic = "abort": a panic must
# end a host process, never logosd. So each module has a process of its own. The
# eighth is lcn_call's: the launcher's own `delivery_module node_state` call before
# "the node is ready" starts it.
if ! ready 600 || ! all_ready "$D1"; then
  fail 1 "not ready: $(tail -10 "$LOUT")"
elif n1=$(hosts | wc -w | tr -d ' ') && [ "$n1" != 8 ]; then
  fail 1 "$n1 module host processes for 7 modules and lcn_call"
else
  pass 1 "ready, all 7 instances ready in 8 host processes (lcn_call's with them) and delivery running ($(states "$D1"))"
fi

# A transfer between two of the devnet's addresses, from the one with the least
# funds above 1e9 (from the key with 1e9 it is `spend-refused`; the stake key has
# the most). Check 19 looks for its record after the upgrade.
SPEND_ID=00112233445566778899aabbccddeeff
spend() {
  local a b from to r
  for a in $(lj "$D1" call blockchain_module known_addresses | jq -r '.result.addresses[]'); do
    b=$(lj "$D1" call blockchain_module balance "address=$a" | jq -r '.result.balance // 0')
    echo "$b $a"
  done | sort -n >"$LC/balances"
  from=$(awk '$1 > 1000000000 {print $2; exit}' "$LC/balances")
  to=$(awk -v f="$from" '$2 != f {print $2; exit}' "$LC/balances")
  [ -n "$from" ] && [ -n "$to" ] || { cat "$LC/balances"; return 1; }
  r=$(lj "$D1" call blockchain_module transfer_funds --request "{\"request_id\": \"$SPEND_ID\",
    \"change_public_key\": \"$from\", \"funding_public_keys\": [\"$from\"],
    \"recipient_public_key\": \"$to\", \"amount\": 1000}")
  [ "$(printf '%s' "$r" | jq -r .result.status)" = submitted ] || { echo "  $r"; cat "$LC/balances"; return 1; }
  printf '%s' "$r" | jq -r .result.tx_hash >"$LC/spend-tx"
}

# The spend's record still names its transaction.
spend_kept() {
  local r
  r=$(lj "$D1" call blockchain_module spend_status "request_id=$SPEND_ID") || return 1
  echo "  spend_status: $(printf '%s' "$r" | jq -c .result)"
  case "$(printf '%s' "$r" | jq -r .result.status)" in submitted | included) ;; *) return 1 ;; esac
  [ "$(printf '%s' "$r" | jq -r .result.tx_hash)" = "$(cat "$LC/spend-tx")" ]
}

# --- 2. lcn-node ctl across all 7 modules -------------------------------------
step "check 2: lcn-node ctl runs calls on all 7 modules"
c2() {
  local sample=$LC/sample.bin r up cid down hex want got om_port
  head -c 65536 /dev/urandom >"$sample"
  r=$(lj "$D1" call storage_module storage.upload_init) || return 1
  up=$(printf '%s' "$r" | jq -r .result.session)
  lj "$D1" call storage_module storage.upload_chunk "session=$up" "data=@$sample" >/dev/null || return 1
  r=$(lj "$D1" call storage_module storage.upload_finalize "session=$up") || return 1
  cid=$(printf '%s' "$r" | jq -r .result.cid)
  echo "$cid" >"$LC/cid"
  r=$(lj "$D1" call storage_module storage.download_init "cid=$cid" local=true) || return 1
  down=$(printf '%s' "$r" | jq -r .result.session)
  hex=""
  while :; do
    r=$(lj "$D1" call storage_module storage.download_chunk "session=$down") || return 1
    hex="$hex$(printf '%s' "$r" | jq -j .result.data)"
    [ "$(printf '%s' "$r" | jq -r .result.eof)" = true ] && break
  done
  want=$(od -An -v -tx1 "$sample" | tr -d ' \n')
  [ "$want" = "$hex" ] || { echo "  storage bytes differ"; return 1; }
  echo "  storage: 65536 bytes round-tripped (cid $cid)"

  r=$(lj "$D1" call lez_rln_module wallet_status) || return 1
  [ "$(printf '%s' "$r" | jq -r .status)" = ok ] || return 1
  echo "  lez_rln: wallet_status ok"

  r=$(lj "$D1" call rln_module get_memberships "registry_id=$RLN_REG") || return 1
  [ "$(printf '%s' "$r" | jq -r .status)" = ok ] || return 1
  echo "  rln: get_memberships ok"

  r=$(lj "$D1" call membership_allocation_client_module peer_id) || return 1
  [ "$(printf '%s' "$r" | jq -r .status)" = ok ] || return 1
  echo "  membership_alloc: peer_id ok"

  r=$(lj "$D1" call delivery_module node_info field=rln-mounted) || return 1
  [ "$(printf '%s' "$r" | jq -r .result.value)" = true ] || return 1
  lj "$D1" call delivery_module subscribe content_topic=/logos/1/lc/proto >/dev/null || return 1
  printf 'lc-msg' >"$LC/msg.bin"
  r=$(lj "$D1" call delivery_module send content_topic=/logos/1/lc/proto "payload=@$LC/msg.bin") || return 1
  [ "$(printf '%s' "$r" | jq -r .status)" = ok ] || return 1
  echo "  delivery: rln-mounted=true, subscribe & send ok"

  rises "$D1" || { echo "  blockchain height did not rise"; return 1; }
  devnet_keys "$D1" || { echo "  wallet lacks devnet addresses"; return 1; }
  r=$(lj "$D1" call blockchain_module known_addresses) || return 1
  lj "$D1" call blockchain_module balance "address=$(printf '%s' "$r" | jq -r '.result.addresses[0]')" >/dev/null || return 1
  got=$("$LN" --data-dir "$D1" ctl --json --timeout 120000 subscribe blockchain_module \
    chain_progress --for 15s | wc -l | tr -d ' ')
  echo "  blockchain: height rose, wallet ok, chain_progress events in 15 s: $got"
  [ "$got" -gt 0 ] || return 1

  # The operator's CLI holds blockchain's `pow-mining` and `spend` classes. (That
  # no other consumer does is the flake check `policy`.) The library may stop
  # mining by itself, so only the stopped state is asserted.
  for r in pow_start_mining pow_stop_mining; do
    [ "$(lj "$D1" call blockchain_module $r | jq -r .result.status)" = ok ] || { echo "  $r failed"; return 1; }
  done
  [ "$(lj "$D1" call blockchain_module pow_status | jq -r .result.mining)" = false ] || return 1
  spend || { echo "  the transfer failed"; return 1; }
  echo "  blockchain: pow_start_mining and pow_stop_mining ok, transfer submitted ($(cat "$LC/spend-tx"))"

  r=$(lj "$D1" call openmetrics_module get_info) || return 1
  om_port=$(printf '%s' "$r" | jq -r .result.port)
  [ "$(curl -fsS "http://127.0.0.1:${om_port}/health")" = "ok" ] || return 1
  echo "  openmetrics: /health ok on 127.0.0.1:${om_port}"

  got=$(hosts | wc -w | tr -d ' ')
  echo "  Module Hosts: $got ($(hosts))"
  [ "$got" = 8 ]
}
if c2; then
  pass 2 "all 7 modules exercised, events received; 8 Module Hosts"
else
  fail 2 "a ctl call failed or not 8 Module Hosts"
fi

# --- 3. SIGINT (W3-S stop) ----------------------------------------------------
step "check 3: SIGINT to the launcher (W3-S stop)"
H1=$(height "$D1")
echo "$H1" >"$LC/height"
lpid=$(logosd_pid "$D1")
stop_run
if [ "$LCODE" = 0 ] && grep -q "with 8 Module Hosts" "$LOUT" &&
  grep -q -- "--- daemon stop --wait" "$LOUT" && ! grep -q -- "--- storage.stop" "$LOUT" &&
  ! grep -q "lcn-node: SIGTERM to logosd (pid" "$LOUT" && ! alive "$lpid" && no_hosts; then
  pass 3 "exit 0, W3-S daemon stop, logosd gone, none of its 8 Module Hosts left"
else
  fail 3 "exit $LCODE; hosts left: $(hosts); $(tail -5 "$LOUT")"
fi

# --- 4. Second run ------------------------------------------------------------
step "check 4: the second run: same keystore, state kept, all 7 started again"
K1=$(ksum "$D1")
launch second "$D1"
c4() {
  ready || return 1
  all_ready "$D1" || return 1
  [ "$(ksum "$D1")" = "$K1" ] || { echo "  keystore changed"; return 1; }
  ! grep -q "first run" "$LOUT" || { echo "  first run ran again"; return 1; }
  local h m
  h=$(height "$D1")
  [ "$h" -ge "$(cat "$LC/height")" ] || { echo "  height regressed: $h"; return 1; }
  lj "$D1" call storage_module storage.download_init "cid=$(cat "$LC/cid")" local=true >/dev/null ||
    { echo "  storage lost file"; return 1; }
  for m in "storage_module storage" "lez_rln_module lez_rln" "rln_module rln" "membership_allocation_client_module membership_alloc" "delivery_module delivery" "blockchain_module blockchain" "openmetrics_module openmetrics"; do
    set -- $m
    [ "$(lj "$D1" module status "$1" --instance "$2" | jq -r .result.execution.intent)" = requested ] ||
      return 1
  done
  echo "  keystore $K1, height $h (was $(cat "$LC/height")), file present, all 7 intents requested"
}
if c4 && stop_run && [ "$LCODE" = 0 ]; then
  pass 4 "ready, same keystore, state kept, all 7 resumed by the orchestrator"
else
  fail 4 "$(tail -5 "$LOUT")"
  leftover
fi

# --- 5. Another path, equal bytes ---------------------------------------------
step "check 5: another storage package path with equal bytes"
cp -R "$P_SPKG" "$LC/storage-copy"
chmod -R u+w "$LC/storage-copy"
cp "$D1/config/daemon-config.cbor" "$LC/first-config.cbor"
launch_inner otherpath "$D1" "LCN_NODE_STORAGE_MODULE=$LC/storage-copy"
if ready && grep -q "set again" "$LOUT" && grep -q "the storage library: .* -> $LC/storage-copy" "$LOUT" &&
  ! grep -q "changed by hand" "$LOUT" && all_ready "$D1" && stop_run && [ "$LCODE" = 0 ]; then
  cp "$D1/config/daemon-config.cbor" "$LC/copy-config.cbor"
  # As if that lcn-node had been ended just after `daemon config set` took effect:
  # the configuration is lcn-node's own all the same.
  cp "$D1/session/daemon-config.cbor" "$D1/config/next-daemon-config.cbor"
  cp "$LC/first-config.cbor" "$D1/config/daemon-config.cbor"
  if run_ready back "$D1" && grep -q "the storage library: $LC/storage-copy/.* -> " "$LOUT" &&
    ! grep -q "changed by hand" "$LOUT"; then
    newout handset
    "$LN" --data-dir "$D1" ctl daemon config set "@$LC/copy-config.cbor" >"$LOUT" 2>&1
    cat "$LOUT"
    handset=$LOUT
    launch afterhand "$D1"
    if ready && grep -q "a change to the configuration holds until" "$handset" &&
      grep -q "changed by hand" "$LOUT" &&
      grep -q "the storage library: $LC/storage-copy/.* -> " "$LOUT" && all_ready "$D1" &&
      stop_run && [ "$LCODE" = 0 ]; then
      kept=$(ls "$D1"/config/replaced/replaced-configuration-*.cbor 2>/dev/null | head -1)
      grep "changed by hand" "$LOUT"
      if [ -n "$kept" ] && cmp -s "$kept" "$LC/copy-config.cbor" &&
        [ "$(stat -c %a "$kept" 2>/dev/null || stat -f %Lp "$kept")" = 600 ]; then
        pass 5 "set again (storage's path), ready; and back; hand set replaced & kept 0600"
      else
        fail 5 "replaced bytes: ${kept:-none kept}"
      fi
    else
      fail 5 "after hand set: $(tail -5 "$LOUT")"
    fi
  else
    fail 5 "run back: $(tail -5 "$LOUT")"
  fi
else
  fail 5 "$(tail -8 "$LOUT")"
  leftover
fi

# --- 6. Session path too long -------------------------------------------------
step "check 6: a session path longer than $LIMIT bytes"
long=$LC/$(printf 'x%.0s' $(seq 1 80))
newout toolong
"$LN" --data-dir "$long" >"$LOUT" 2>&1
code=$?
cat "$LOUT"
if [ $code = 1 ] && grep -q "at most $LIMIT" "$LOUT" && [ ! -e "$long" ]; then
  pass 6 "refused with the limit ($LIMIT), nothing written"
else
  fail 6 "exit $code"
fi

# --- 7. logosd killed under launcher ------------------------------------------
step "check 7: logosd killed under the launcher"
launch killed "$D1"
if ready; then
  lpid=$(logosd_pid "$D1")
  kill -KILL "$lpid"
  await_exit 60
  out7=$LOUT
  code7=$LCODE
  if [ "$code7" = 137 ] && grep -q "was ended by SIGKILL" "$out7" && no_hosts; then
    if run_ready afterkill "$D1"; then
      pass 7 "reported, exit 137, no Module Host left, next run ready"
    else
      fail 7 "next run: $(tail -5 "$LOUT")"
    fi
  else
    fail 7 "exit $code7; hosts: $(hosts); $(tail -5 "$out7")"
  fi
else
  fail 7 "not ready"
fi
leftover

# --- 8. Changed library -------------------------------------------------------
step "check 8: a blockchain library with other bytes"
cp -R "$P_BPKG" "$LC/bc-changed"
chmod -R u+w "$LC/bc-changed"
printf '\0' >>"$LC/bc-changed/lib/liblogos_blockchain_module.$EXT"
before=$(cd "$D1" && find . -type f -not -path './session/*' -print0 | xargs -0 $(command -v sha256sum >/dev/null && echo sha256sum || echo "shasum -a 256") | sort)
launch_inner changedlib "$D1" "LCN_NODE_BLOCKCHAIN_MODULE=$LC/bc-changed"
await_exit 120
cat "$LOUT"
after=$(cd "$D1" && find . -type f -not -path './session/*' -print0 | xargs -0 $(command -v sha256sum >/dev/null && echo sha256sum || echo "shasum -a 256") | sort)
if [ "$LCODE" = 1 ] && grep -q "the blockchain library's BLAKE3-256" "$LOUT" &&
  ! grep -q "logosd started" "$LOUT" && [ "$before" = "$after" ]; then
  if run_ready samebuild "$D1"; then
    pass 8 "refused, difference named, nothing written; making build still starts it"
  else
    fail 8 "making build: $(tail -5 "$LOUT")"
  fi
else
  fail 8 "exit $LCODE, files changed: $([ "$before" = "$after" ] && echo no || echo yes)"
fi

# --- 9. Interrupted first run -------------------------------------------------
step "check 9: a first run interrupted after logosctl init, before the keystore"
shim=$LC/logosctl-interrupts-after-init
cat >"$shim" <<EOF
#!$(command -v bash)
"$P_LOGOSCTL" "\$@"
rc=\$?
case " \$* " in *" init "*) [ \$rc = 0 ] && kill -INT \$PPID && sleep 3 ;; esac
exit \$rc
EOF
chmod +x "$shim"
launch_inner interrupted "$D9" "LCN_NODE_LOGOSCTL=$shim"
await_exit 300
cat "$LOUT"
if [ "$LCODE" = 130 ] && [ -e "$D9/lcn-node.creating" ] && [ ! -e "$D9/lcn-node.json" ] &&
  [ -d "$D9/session" ] && [ -z "$(ksum "$D9")" ]; then
  echo "  left: lcn-node.creating, session/ without keystore"
  # The operator's file outlives it, and a fault in it is found before the keystore step.
  line9="policy add-rule --kind deny --subject-instance lcn_call --action call --contract storage_module --method storage.upload_init"
  printf '%s\n' "${line9}x" >>"$D9/config/own-changes"
  launch faulty9 "$D9"
  await_exit 120
  cat "$LOUT"
  early9=no
  [ "$LCODE" = 1 ] && grep -q "has no method" "$LOUT" && ! grep -q "devnet keystore" "$LOUT" && early9=yes
  sed -i.bak 's/upload_initx$/upload_init/' "$D9/config/own-changes" && rm "$D9/config/own-changes.bak" &&
    chmod 600 "$D9/config/own-changes"
  launch completes "$D9"
  if ready 600 && grep -q "unfinished first run" "$LOUT" && [ -e "$D9/lcn-node.json" ] &&
    [ ! -e "$D9/lcn-node.creating" ] && devnet_keys "$D9" && rises "$D9" && [ $early9 = yes ] &&
    grep -q "1 line of your own (1 rule, 0 settings)" "$LOUT" && grep -qxF "$line9" "$D9/config/own-changes"; then
    stop_run
    pass 9 "exit 130 left unfinished first run; next run completed it with devnet keys & blocks, and with the operator's line"
  else
    fail 9 "next run: $(tail -5 "$LOUT")"
  fi
else
  fail 9 "exit $LCODE"
fi
leftover

# --- 10. Ctrl+C during start --------------------------------------------------
step "check 10: SIGINT during the start"
launch duringstart "$D1"
c10() {
  await_line "logosd started" 120 || return 1
  note_logosd
  local lpid t10
  lpid=$(logosd_pid "$D1")
  kill -INT "$LPID"
  t10=$SECONDS
  await_exit 180 || return 1
  t10=$((SECONDS - t10))
  cat "$LOUT"
  echo "  the stop took $t10 s"
  [ "$LCODE" = 130 ] && grep -q "during the start" "$LOUT" && ! alive "$lpid" && no_hosts &&
    ! pgrep -f "logosctl --session-dir $D1/session" >/dev/null || return 1
  # logosd was told to stop and did: nobody waited for it in vain and killed it.
  ! grep -q "SIGKILL" <(grep -v "a third time: SIGKILL" "$LOUT") && [ "$t10" -le 15 ] || return 1
  run_ready afterstart "$D1"
}
if c10; then
  pass 10 "exit 130, logosd stopped by itself within 15 s, no process left, next run ready"
else
  fail 10 "exit ${LCODE:-?}: $(tail -5 "$LOUT")"
fi
leftover

# --- 11. SIGTERM, SIGHUP, and closed terminal PTY -----------------------------
step "check 11: SIGTERM, SIGHUP, and closed terminal to the launcher"
ok11=1
for sig in TERM HUP; do
  launch "sig$sig" "$D1"
  if ready; then
    lpid=$(logosd_pid "$D1")
    kill -"$sig" "$LPID"
    await_exit 180
    if [ "$LCODE" = 0 ] && grep -q "SIG$sig" "$LOUT" && grep -q -- "--- daemon stop --wait" "$LOUT" &&
      ! alive "$lpid" && no_hosts; then
      echo "  SIG$sig: exit 0, stop ran, no Module Host left"
    else
      ok11=0
      echo "  SIG$sig: exit $LCODE: $(tail -5 "$LOUT")"
    fi
  else
    ok11=0
  fi
  leftover
done

cat >"$LC/hangup.py" <<'PY'
import os, pty, select, signal, sys, time
shell, command, out = sys.argv[1:4]
name = os.path.basename(shell)
argv = {"zsh": [shell, "-f", "-i"], "bash": [shell, "--norc", "--noprofile", "-i"]}.get(
    name, [shell, "-i"])
pid, fd = pty.fork()
if pid == 0:
    os.execv(shell, argv)
log = open(out, "wb")
seen = b""
def note(text):
    log.write(b"\n[hangup.py: " + text.encode() + b"]\n"); log.flush()
def read(until, seconds):
    global seen
    end = time.time() + seconds
    while time.time() < end:
        if any(u in seen for u in until):
            return True
        r, _, _ = select.select([fd], [], [], 0.5)
        if not r:
            continue
        try:
            chunk = os.read(fd, 65536)
        except OSError:
            return False
        if not chunk:
            return False
        log.write(chunk); log.flush(); seen += chunk
    return any(u in seen for u in until)
read([], 1)
os.write(fd, command.encode() + b"\n")
failed = [b"the start failed", b"during the start", b"is not the one", b"another lcn-node",
          b"already runs", b"cannot", b"is taken"]
read([b"the node is ready"] + failed, 600)
if b"the node is ready" not in seen:
    note("not ready")
    sys.exit(1)
read([b"Ctrl+C stops the node"], 30)
try:
    note("the terminal's foreground group %d, the shell's pid %d" % (os.tcgetpgrp(fd), pid))
except OSError as e:
    note("the terminal's foreground group: %s" % e)
os.kill(pid, signal.SIGHUP)
note("SIGHUP to the shell")
read([b"Module Host left"], 200)
read([b"\x00never"], 10)
PY

# The SIGHUP that reaches `daemon stop` before its setpgid cannot be timed, so a
# logosctl stand-in ends itself with it: the first stop, then the first two.
cat >"$LC/logosctl-hup" <<SH
#!$BASH
case " \$* " in
*" daemon stop "*)
  echo >>"$LC/hup-stops"
  [ "\$(wc -l <"$LC/hup-stops")" -le "\$(cat "$LC/hup-times")" ] && kill -HUP \$\$
  ;;
esac
exec "$P_LOGOSCTL" "\$@"
SH
chmod +x "$LC/logosctl-hup"
for times in 1 2; do
  echo "$times" >"$LC/hup-times"
  rm -f "$LC/hup-stops"
  launch_inner "hupstop$times" "$D1" "LCN_NODE_LOGOSCTL=$LC/logosctl-hup"
  if ready; then
    lpid=$(logosd_pid "$D1")
    kill -HUP "$LPID"
    await_exit 180
    again=$(grep -c "SIGHUP ended daemon stop: running it once more" "$LOUT")
    stops=$(wc -l <"$LC/hup-stops" | tr -d ' ')
    if grep -q "lcn-node: SIGTERM to logosd (pid" "$LOUT"; then term=1; else term=0; fi
    if [ "$LCODE" = 0 ] && [ "$again" = 1 ] && [ "$stops" = 2 ] && [ $term = $((times - 1)) ] &&
      ! alive "$lpid" && no_hosts; then
      echo "  daemon stop ended by SIGHUP $times times: run $stops times, SIGTERM to logosd: $term, exit 0"
    else
      ok11=0
      echo "  daemon stop ended by SIGHUP $times times: $again repeats, $stops stops, SIGTERM $term, exit $LCODE: $(tail -8 "$LOUT")"
    fi
  else
    ok11=0
  fi
  leftover
done

newout closedterminal
tshell=$(command -v bash || echo /bin/sh)
echo "  [run] lcn-node --data-dir $D1 on PTY ($tshell), then SIGHUP to shell"
python3 "$LC/hangup.py" "$tshell" "'$LN' --data-dir '$D1'" "$LOUT"
LPID=""
lpid=$(logosd_pid "$D1")
CUR=$D1
note_logosd
tr -d '\r' <"$LOUT" | sed -n '/hangup.py/,$p'
job=$(sed -n 's/.*the terminal.s foreground group \([0-9][0-9]*\),.*/\1/p' "$LOUT" | head -1)
t11=$SECONDS
ended=0
for i in $(seq 1 900); do
  alive "${job:-0}" || alive "$lpid" || { ended=1; break; }
  sleep 0.1
done
t11=$((SECONDS - t11))
err=$D1/logs/logosd.err
echo "  launcher (pid ${job:-?}) and logosd (pid $lpid) ended: $ended, $t11 s after terminal closed"
if [ -n "$job" ] && [ $ended = 1 ] && grep -q "the node is ready" "$LOUT" &&
  grep -q "logosctl: shutdown_runtime from .*: OK" "$err" && grep -q "info: stopped" "$err" &&
  ! grep -q "SIGTERM: shutting down" "$err" && ! grep -q "SIGHUP: " "$err" && no_hosts; then
  echo "  closed terminal: control stop, no signal to logosd, 0 Module Hosts left"
else
  ok11=0
  echo "  closed terminal failed: $(tr -d '\r' <"$LOUT" | tail -5)"
fi
leftover
if [ $ok11 = 1 ]; then
  pass 11 "SIGTERM, SIGHUP, and closed terminal PTY: same clean stop as check 3; a daemon stop that SIGHUP ended runs once more"
else
  fail 11 "see above"
fi

# --- 12. Launcher killed with SIGKILL -----------------------------------------
step "check 12: the launcher killed with SIGKILL"
launch orphan "$D1"
c12() {
  ready || return 1
  local lpid
  lpid=$(logosd_pid "$D1")
  kill -KILL "$LPID"
  wait "$LPID" 2>/dev/null
  LPID=""
  sleep 1
  alive "$lpid" || { echo "  logosd ended with launcher"; return 1; }
  all_ready "$D1" || return 1
  echo "  logosd $lpid runs on, all 5 ready"
  newout refused
  "$LN" --data-dir "$D1" >"$LOUT" 2>&1 && return 1
  cat "$LOUT"
  grep -q "already runs" "$LOUT" && grep -q "lcn-node --data-dir $D1 stop" "$LOUT" || return 1
  newout stop
  "$LN" --data-dir "$D1" stop >"$LOUT" 2>&1 || { cat "$LOUT"; return 1; }
  cat "$LOUT"
  ! alive "$lpid" && no_hosts || return 1
  run_ready afterorphan "$D1"
}
if c12; then
  pass 12 "logosd kept running; next run refused with stop line; lcn-node stop; then a run"
else
  fail 12 "$(tail -5 "$LOUT")"
fi
leftover

# --- 13. Second launcher ------------------------------------------------------
step "check 13: a second launcher on the same data directory"
launch first13 "$D1"
c13() {
  ready || return 1
  local first=$LPID lpid out
  lpid=$(logosd_pid "$D1")
  out=$LC/runs/second-launcher.out
  "$LN" --data-dir "$D1" >"$out" 2>&1 && return 1
  cat "$out"
  grep -q "another lcn-node (pid $first) runs on" "$out" || return 1
  kill -0 "$first" && alive "$lpid" && all_ready "$D1" || return 1
  [ "$(logosd_pid "$D1")" = "$lpid" ] || return 1
  stop_run && [ "$LCODE" = 0 ]
}
if c13; then pass 13 "refused naming the first; the first untouched"; else fail 13 "$(tail -5 "$LOUT")"; fi
leftover

# --- 14. Escalation (second and third SIGINT during held stop) ----------------
step "check 14: a second and a third SIGINT during a stop held open"
launch escalate "$D1"
c14() {
  ready || return 1
  local lpid
  lpid=$(logosd_pid "$D1")
  kill -STOP "$lpid"
  kill -INT "$LPID"
  await_line "--- daemon stop --wait" 10 || return 1
  sleep 2
  kill -INT "$LPID"
  await_line "lcn-node: SIGTERM to logosd (pid" 10 || return 1
  sleep 2
  kill -INT "$LPID"
  await_line "SIGKILL to logosd" 10 || return 1
  await_exit 60 || return 1
  cat "$LOUT"
  echo "  launcher exited $LCODE"
  ! alive "$lpid" && no_hosts || return 1
  run_ready afterescalation "$D1"
}
if c14; then
  pass 14 "SIGTERM then SIGKILL to logosd; logosd gone, 0 Module Hosts; next run ready"
else
  fail 14 "$(tail -5 "$LOUT")"
fi
leftover

# --- 21. A stop while the shutdown already runs --------------------------------
step "check 21: SIGINT while a shutdown that somebody else asked for runs"
# The Module Host of logosd $1 with an open file in the state directory of instance $2.
# (Its library is a copy with a name that says nothing.)
host_of() {
  local p f
  for p in $(pgrep -fx "logos-module-host --parent=$1"); do
    for f in "/proc/$p/fd"/*; do
      case "$(readlink "$f")" in "$D1/session/state/modules/$2"/*) echo "$p"; return 0 ;; esac
    done
  done
  return 1
}
await_gone() { # the control socket of $1
  local i
  for i in $(seq 1 400); do
    [ -e "$1/session/run/logosctl.sock" ] || return 0
    sleep 0.05
  done
  return 1
}
# Nobody hurried logosd: all it was asked to prepare is prepared, and it ended by itself.
unhurried() {
  local err=$1/logs/logosd.err
  grep "preparation: " "$err" | tail -3
  grep -q "shutdown_runtime: preparation: 3 prepared" "$err" && grep -q "info: stopped" "$err" &&
    ! grep -q "SIGTERM" "$err"
}
quiet_stop() { ! grep -E "SIGTERM to logosd \(pid|SIGKILL to logosd \(pid" "$LOUT"; }
c21() {
  local lpid held
  # While storage takes its time to prepare: the control socket still answers.
  launch preparing21 "$D1"
  ready || return 1
  lpid=$(logosd_pid "$D1")
  held=$(host_of "$lpid" storage)
  [ -n "$held" ] || { echo "  no host of storage"; return 1; }
  kill -STOP "$held"
  lj "$D1" daemon stop >/dev/null 2>&1 &
  sleep 1
  kill -INT "$LPID"
  sleep 3
  kill -CONT "$held"
  await_exit 120 || return 1
  cat "$LOUT"
  [ "$LCODE" = 0 ] && quiet_stop && unhurried "$D1" && ! alive "$lpid" && no_hosts &&
    ! grep -q "no daemon answers" "$LOUT" || return 1
  # After the preparations, while blockchain takes its time to end: no socket.
  launch ending21 "$D1"
  ready || return 1
  lpid=$(logosd_pid "$D1")
  held=$(host_of "$lpid" blockchain)
  [ -n "$held" ] || { echo "  no host of blockchain"; return 1; }
  kill -STOP "$held"
  lj "$D1" daemon stop >/dev/null 2>&1 &
  await_gone "$D1" || { kill -CONT "$held"; echo "  the socket stayed"; return 1; }
  kill -INT "$LPID"
  await_line "the shutdown is already running" 20 || { kill -CONT "$held"; return 1; }
  sleep 2
  kill -CONT "$held"
  await_exit 120 || return 1
  cat "$LOUT"
  [ "$LCODE" = 0 ] && quiet_stop && unhurried "$D1" && ! alive "$lpid" && no_hosts
}
if c21; then
  pass 21 "no signal to logosd: storage, delivery and openmetrics prepared, logosd ended by itself"
else
  fail 21 "exit ${LCODE:-?}: $(tail -5 "$LOUT")"
fi
leftover

# --- 22. lcn-node stop for a logosd without a control socket -------------------
step "check 22: lcn-node stop, launcher gone, before logosd opens its socket and after it closed it"
orphan() { # kills the launcher, so that nobody knows whether logosd answered
  kill -KILL "$LPID"
  wait "$LPID" 2>/dev/null
  LPID=""
}
c22() {
  local lpid held t22 i
  launch early22 "$D1"
  await_line "logosd started" 120 || return 1
  note_logosd
  lpid=$(logosd_pid "$D1")
  orphan
  newout stop-early22
  t22=$SECONDS
  for i in $(seq 1 50); do
    "$LN" --data-dir "$D1" stop >"$LOUT" 2>&1
    LCODE=$?
    # Before logosd holds the session's lock no node is seen.
    grep -q "no node runs" "$LOUT" && alive "$lpid" || break
    sleep 0.1
  done
  t22=$((SECONDS - t22))
  cat "$LOUT"
  echo "  the stop took $t22 s"
  if grep -q "no control socket" "$LOUT"; then
    echo "  it came before the control socket: the launcher waited for it"
  else
    echo "  it came when the control socket was open: no wait"
  fi
  [ "$LCODE" = 0 ] && ! alive "$lpid" && no_hosts && [ "$t22" -le 25 ] &&
    grep -q "stopping the node" "$LOUT" &&
    ! grep -q "SIGKILL to logosd (pid" "$LOUT" || return 1
  launch ending22 "$D1"
  ready || return 1
  lpid=$(logosd_pid "$D1")
  orphan
  held=$(host_of "$lpid" blockchain)
  [ -n "$held" ] || { echo "  no host of blockchain"; return 1; }
  kill -STOP "$held"
  lj "$D1" daemon stop >/dev/null 2>&1 &
  await_gone "$D1" || { kill -CONT "$held"; echo "  the socket stayed"; return 1; }
  newout stop-ending22
  "$LN" --data-dir "$D1" stop >"$LOUT" 2>&1 &
  LPID=$!
  sleep 3
  kill -CONT "$held"
  await_exit 120 || return 1
  cat "$LOUT"
  [ "$LCODE" = 0 ] && quiet_stop && unhurried "$D1" && ! alive "$lpid" && no_hosts || return 1
  run_ready after22 "$D1"
}
if c22; then
  pass 22 "a starting logosd stopped by itself; one that was ending got no signal; next run ready"
else
  fail 22 "exit ${LCODE:-?}: $(tail -5 "$LOUT")"
fi
leftover

# --- 18. Stopped intent -------------------------------------------------------
step "check 18: an instance stopped by hand, then a new run"
launch stopbyhand "$D1"
c18() {
  ready || return 1
  lj "$D1" module stop storage_module --instance storage >/dev/null || return 1
  lj "$D1" module wait storage_module --instance storage --state unloaded >/dev/null || return 1
  stop_run && [ "$LCODE" = 0 ] || return 1
  local t0=$SECONDS
  launch named "$D1"
  ready 120 || return 1
  echo "  ready in $((SECONDS - t0)) s"
  grep -q "storage (storage_module) is stopped" "$LOUT" &&
    grep -q "lcn-node --data-dir $D1 ctl module start storage_module --instance storage" "$LOUT" &&
    [ $((SECONDS - t0)) -lt 120 ] || return 1
  "$LN" --data-dir "$D1" ctl module start storage_module --instance storage >/dev/null &&
    lj "$D1" module wait storage_module --instance storage --state ready >/dev/null &&
    all_ready "$D1" || return 1
  echo "  started again with named line: all 5 ready"
  stop_run && [ "$LCODE" = 0 ]
}
if c18; then pass 18 "named with start line, not waited for; that line starts it"; else fail 18 "$(tail -5 "$LOUT")"; fi
leftover

# --- 15. Stop after a failed start --------------------------------------------
step "check 15: a stop after a failed start (storage key 0644) still shuts down cleanly"
key=$D1/session/state/modules/storage/key
[ -f "$key" ] || echo "  no $key"
chmod 644 "$key"
t15=$SECONDS
launch failedstart "$D1"
await_exit 400
t15=$((SECONDS - t15))
note_logosd
cat "$LOUT"
chmod 600 "$key"
echo "  the run took $t15 s"
if [ "$LCODE" = 1 ] && grep -q "the start failed: storage failed" "$LOUT" &&
  grep -q -- "--- daemon stop --wait" "$LOUT" && grep -q "logosd exited with status 0" "$LOUT" &&
  [ "$t15" -lt 150 ] && no_hosts; then
  pass 15 "failed start triggered clean W3-S stop, logosd exited 0, launcher exit 1, 0 Module Hosts"
else
  fail 15 "exit $LCODE"
fi
leftover
step "after check 15: storage key 0600 again, restore all 7 ready"
launch restore "$D1"
if ready 400 && all_ready "$D1"; then
  echo "  all 7 restored and ready"
else
  echo "  restore failed: $(tail -5 "$LOUT")"
fi
stop_run
leftover

# --- 16. Taken blockchain port ------------------------------------------------
step "check 16: a taken blockchain port"
port=$(jq -r .choices.blockchain_port "$D1/lcn-node.json")
perl -MIO::Socket::INET -e '
  my $s = IO::Socket::INET->new(LocalAddr => "127.0.0.1", LocalPort => $ARGV[0], Proto => "udp")
    or die "bind: $!";
  sleep 120;' "$port" &
holder=$!
sleep 1
newout takenport
"$LN" --data-dir "$D1" >"$LOUT" 2>&1
code=$?
kill "$holder" 2>/dev/null
wait "$holder" 2>/dev/null
cat "$LOUT"
if [ $code = 1 ] && grep -q "swarm port $port on 127.0.0.1 is taken" "$LOUT" && ! grep -q "logosd started" "$LOUT"; then
  pass 16 "port $port named before the start"
else
  fail 16 "exit $code"
fi

# --- 23. An upgrade with nothing to move ----------------------------------------
DC1=$D1/session/daemon-config.cbor
OWN=$D1/config/own-changes
# Two policy rules of an operator's own, one allow and one deny. With `--file FILE`
# they go into FILE, else to the running node.
own_rules() {
  local root kind
  root=$(jq -r .fingerprint.openmetrics_primary_root "$D1/lcn-node.json")
  for kind in allow deny; do
    lj "$D1" policy add-rule "$@" --kind $kind --subject-instance lcn_call --contract "$root" \
      --action call --provider openmetrics >/dev/null || { echo "  the $kind rule is refused"; return 1; }
  done
}
rules_in() {
  lj "$D1" policy show --file "$1" |
    jq '[.. | objects | select(.kind? == "allow" or .kind? == "deny")] | length'
}
kept_files() { find "$D1/config/replaced" -name "$1-configuration-*.cbor" 2>/dev/null | sort; }
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
own_lines() { printf '# mine\n' >"$OWN" && for l in "$@"; do printf '%s\n' "$l" >>"$OWN"; done; }
own_text() { sed 's/^/  | /' "$OWN"; }
own_count() { grep -vc '^#\|^$' "$OWN"; }
# Rules for these tests, as an operator writes them.
DENY="policy add-rule --kind deny --subject-instance lcn_call --action call"
UPLOAD="$DENY --contract storage_module --method storage.upload_init --provider storage"
INFO="$DENY --contract blockchain_module --method node_info"
BALANCE="$DENY --contract blockchain_module --method balance"
OMDENY="--kind deny .*--contract openmetrics_module .*openmetrics"
refused_in() { # METHOD "v4 v3 v2 v1" [ARG...]: refused in each of these versions
  local v m=$1 versions=$2 code
  shift 2
  for v in $versions; do
    code=$(lj "$D1" call blockchain_module "$m" "$@" --contract "$(jq -r ".fingerprint.blockchain_${v}_root" "$D1/lcn-node.json")" | jq -r .code)
    [ "$code" = NOT_AUTHORISED ] || { echo "  $m in $v: $code"; return 1; }
  done
  # Without --contract the call asks for v3.
  code=$(lj "$D1" call blockchain_module "$m" "$@" | jq -r .code)
  [ "$code" = NOT_AUTHORISED ] || { echo "  $m without --contract: $code"; return 1; }
}
info_refused() { refused_in node_info "$1"; }
balance_refused() {
  refused_in balance "$1" "address=$(lj "$D1" call blockchain_module known_addresses | jq -r '.result.addresses[0]')"
}
level_warns() { # INSTANCE: its log.level is "warn"; the value is CBOR in hex, "level" and then "warn"
  lj "$D1" config get "$1" | jq -r .result.state.current.value | grep -q 6c6576656c647761726e ||
    { echo "  the setting is not in force on $1"; return 1; }
}
upload_code() { lj "$D1" call storage_module storage.upload_init | jq -r '.code // "none"'; }
upload_refused() { [ "$(upload_code)" = NOT_AUTHORISED ] || { echo "  storage.upload_init: $(upload_code)"; return 1; }; }

step "check 23: an upgrade with nothing to move keeps the configuration it replaces"
c23() {
  local own kept
  # The starts before made the file, with comments alone.
  [ "$(mode_of "$OWN")" = 600 ] && [ "$(own_count)" = 0 ] || { echo "  $OWN: $(mode_of "$OWN")"; return 1; }
  own=$(rules_in "$DC1") && [ "$own" -gt 0 ] || return 1
  own_rules --file "$DC1" || return 1
  [ "$(rules_in "$DC1")" = $((own + 2)) ] || return 1
  cp "$DC1" "$LC/own-rules.cbor"
  # As an earlier lcn-node kept them.
  cp "$DC1" "$D1/logs/pre-upgrade-configuration-20260101-000000.cbor"
  launch upgsame23 "$D1" upgrade
  await_exit 120
  cat "$LOUT"
  [ "$LCODE" = 0 ] && grep -q "all 7 modules match this build" "$LOUT" || return 1
  # The deny rule is a line now, and holds; the allow rule goes.
  [ "$(rules_in "$DC1")" = $((own + 1)) ] && [ "$(own_count)" = 1 ] && grep -q -- "$OMDENY" "$OWN" ||
    { own_text; return 1; }
  [ -e "$D1/config/replaced/pre-upgrade-configuration-20260101-000000.cbor" ] &&
    rm "$D1/config/replaced/pre-upgrade-configuration-20260101-000000.cbor" || return 1
  kept=$(kept_files pre-upgrade)
  [ -n "$kept" ] || { echo "  no copy is kept"; return 1; }
  cmp "$kept" "$LC/own-rules.cbor" && [ "$(mode_of "$kept")" = 600 ] &&
    [ "$(mode_of "$D1/config/replaced")" = 700 ] || return 1
  grep -q "kept in config/replaced/${kept##*/}" "$LOUT" || return 1
  [ -z "$(find "$D1/logs" -name '*.cbor')" ] || { echo "  a configuration in logs/"; return 1; }
  # Nothing to replace: no other copy.
  launch upgnone23 "$D1" upgrade
  await_exit 120
  cat "$LOUT"
  [ "$LCODE" = 0 ] && ! grep -q "kept in config/replaced/" "$LOUT" && [ "$(kept_files pre-upgrade)" = "$kept" ] &&
    [ "$(own_count)" = 1 ]
}
if c23; then
  pass 23 "the replaced configuration is kept 0600 with the operator's rules; with nothing to replace, no copy"
else
  fail 23 "$(tail -5 "$LOUT")"
fi
leftover

# --- 24. The operator's own rules: a deny stays, an allow is named -------------
step "check 24: a start and an upgrade write a deny rule into the file and name the other rules that they replace"
GONE="1 policy rule of your own goes with it (1 allow)"
c24() {
  local own kept shown before
  # Taken out of the file: it goes, and that is said.
  own_lines
  launch gone24 "$D1" upgrade
  await_exit 120
  cat "$LOUT"
  [ "$LCODE" = 0 ] && grep -q "taken out of config/own-changes" "$LOUT" && [ "$(own_count)" = 0 ] || return 1
  own=$(rules_in "$DC1") && [ "$own" -gt 0 ] || return 1
  # Added to the running node: logosd writes them into the same file. ctl says on
  # stderr how long they hold, for this node's own configuration only.
  launch rules24 "$D1"
  ready && own_rules 2>"$LC/ctl24.err" && stop_run && [ "$LCODE" = 0 ] || return 1
  [ "$(grep -c "holds until this node's next start or upgrade" "$LC/ctl24.err")" = 1 ] &&
    [ "$(grep -c "writes this rule into config/own-changes" "$LC/ctl24.err")" = 1 ] || { cat "$LC/ctl24.err"; return 1; }
  cp "$DC1" "$LC/other24.cbor"
  own_rules --file "$LC/other24.cbor" 2>"$LC/ctl24.err" || return 1
  cp "$DC1" "$LC/other24.cbor"
  own_rules "--file=$LC/other24.cbor" 2>>"$LC/ctl24.err" || return 1
  ! grep -q "lcn-node:" "$LC/ctl24.err" || return 1
  [ "$(rules_in "$DC1")" = $((own + 2)) ] || return 1
  # The operator writes into the file while lcn-node reads the rule to add: both
  # changes stay. (logosctl runs between the two.)
  cat >"$LC/logosctl-edits" <<END
#!$(command -v bash)
case " \$* " in *"/rule.cbor "*)
  [ -e "$LC/edited24" ] || { touch "$LC/edited24"; printf '# meanwhile' >>"$OWN"; } ;;
esac
exec "$P_LOGOSCTL" "\$@"
END
  chmod +x "$LC/logosctl-edits"
  # `changes` names what goes while it can still be kept.
  "$LN" --data-dir "$D1" changes >"$LC/changes24" 2>&1 || { cat "$LC/changes24"; return 1; }
  sed -n '/set with logosctl/,$p' "$LC/changes24"
  grep -A3 "1 policy rule of your own goes at the next start" "$LC/changes24" |
    grep -q -- "--kind allow .*--contract openmetrics_module .*openmetrics" || return 1
  launch_inner start24 "$D1" "LCN_NODE_LOGOSCTL=$LC/logosctl-edits"
  ready && all_ready "$D1" && stop_run && [ "$LCODE" = 0 ] || return 1
  grep "own-changes\|changed by hand\|policy rule\|deny rule" "$LOUT"
  grep -q "changed by hand" "$LOUT" && grep -qF "$GONE" "$LOUT" &&
    grep -q -- "--kind allow .*--contract openmetrics_module .*openmetrics" "$LOUT" &&
    grep -q "1 deny rule set with logosctl: written into config/own-changes" "$LOUT" &&
    grep -q "was changed just now: it is read again" "$LOUT" &&
    ! grep -q "no path differs" "$LOUT" || return 1
  own_text
  [ "$(head -2 "$OWN")" = "$(printf '# mine\n# meanwhile')" ] && [ "$(own_count)" = 1 ] &&
    grep -q -- "$OMDENY" "$OWN" && [ "$(mode_of "$OWN")" = 600 ] || return 1
  [ "$(rules_in "$DC1")" = $((own + 1)) ] || return 1
  # The command that it names prints the rules.
  kept=$(sed -n 's/.* ctl policy show --file //p' "$LOUT")
  shown=$(rules_in "$kept")
  [ "$shown" = $((own + 2)) ] || { echo "  $kept: ${shown:-no} rules"; return 1; }
  # The next start finds the rule in the file and adds nothing.
  before=$(cksum <"$OWN")
  run_ready again24 "$D1" && ! grep -q "set again\|by hand" "$LOUT" &&
    [ "$(cksum <"$OWN")" = "$before" ] && [ "$(rules_in "$DC1")" = $((own + 1)) ] || return 1
  own_lines
  launch gone24b "$D1" upgrade
  await_exit 120
  [ "$LCODE" = 0 ] && [ "$(rules_in "$DC1")" = "$own" ] || return 1
  # A rule of lcn-node's own that was taken away comes back. (One that was changed
  # is the same to the launcher: the rule that it set is not there.)
  lj "$D1" policy remove-rule --file "$DC1" --index 0 >/dev/null || return 1
  launch back24 "$D1" upgrade
  await_exit 120
  cat "$LOUT"
  [ "$LCODE" = 0 ] && grep -q "1 policy rule of lcn-node's, changed or taken away by hand, comes back (1 allow)" "$LOUT" &&
    ! grep -q "of your own" "$LOUT" && [ "$(rules_in "$DC1")" = "$own" ] || return 1
  # Without the configuration that lcn-node set last it does not say whose they are,
  # and still drops no deny rule.
  own_rules "--file=$DC1" 2>"$LC/ctl24.err" && rm "$D1/config/daemon-config.cbor" || return 1
  [ "$(grep -c "holds until this node's next start or upgrade" "$LC/ctl24.err")" = 1 ] || return 1
  launch unknown24 "$D1" upgrade
  await_exit 120
  cat "$LOUT"
  [ "$LCODE" = 0 ] && grep -q "1 policy rule that this build does not set goes with it (1 allow)" "$LOUT" &&
    grep -q "Whether it was changed by hand is not known" "$LOUT" && [ "$(own_count)" = 1 ] &&
    ! grep -q "configuration was changed by hand\|of your own" "$LOUT" || return 1
  cmp "$D1/config/daemon-config.cbor" "$DC1" || return 1
  # The same after such an end, by the build that had set it: put right at the start.
  cp "$DC1" "$D1/config/next-daemon-config.cbor"
  cp "$LC/copy-config.cbor" "$D1/config/daemon-config.cbor"
  launch noted24 "$D1"
  ready && stop_run && [ "$LCODE" = 0 ] || return 1
  ! grep -q "by hand" "$LOUT" && cmp "$D1/config/daemon-config.cbor" "$DC1"
}
if c24; then
  pass 24 "a deny rule stays and stands in the file once, an allow is named; the kept copy shows them; lcn-node's own is named when it comes back"
else
  fail 24 "$(tail -5 "$LOUT")"
fi
leftover

# --- 26. The operator's own file ----------------------------------------------
step "check 26: rules and settings from config/own-changes, and a deny rule for every version of a contract"
c26() {
  # A rule on a contract leaves its interfaces open, and that is said as long as no
  # other line has them.
  own_lines "$DENY --contract storage_module"
  "$LN" --data-dir "$D1" changes >"$LC/changes26" 2>&1 &&
    grep "does not hold for the interfaces .*lcn.storage_fetch.*lcn.metrics_source" "$LC/changes26" ||
    { cat "$LC/changes26"; return 1; }
  own_lines "$DENY --contract storage_module" "$DENY --contract lcn.storage_fetch" "$DENY --contract lcn.metrics_source"
  "$LN" --data-dir "$D1" changes >"$LC/changes26" 2>&1 && ! grep "does not hold" "$LC/changes26" ||
    { cat "$LC/changes26"; return 1; }
  own_lines "$UPLOAD" "$INFO" \
    "policy add-rule --subject-instance logosctl --scope runtime-control --method set_remote_listener" \
    "daemon config module-config blockchain --set log.level=warn"
  newout changes26
  "$LN" --data-dir "$D1" changes >"$LOUT" 2>&1 || { cat "$LOUT"; return 1; }
  cat "$LOUT"
  grep -q "blockchain_module: v4, v3, v2 and v1" "$LOUT" && grep -q "gives control of the Runtime" "$LOUT" &&
    ! grep -q "warn" "$LOUT" || return 1
  launch own26 "$D1"
  ready || return 1
  grep "own-changes\|  line\|control" "$LOUT"
  grep -q "4 lines of your own (3 rules, 1 setting)" "$LOUT" &&
    grep -q "gives control of the Runtime: line 4: .*set_remote_listener" "$LOUT" || return 1
  all_ready "$D1" && upload_refused && info_refused "v4 v3 v2 v1" || return 1
  level_warns blockchain || return 1
  # A line is tried on the node first: the same names, and each version that has the
  # method (`balance` is not in v1).
  # shellcheck disable=SC2086
  "$LN" --data-dir "$D1" ctl $BALANCE --provider blockchain 2>&1 | sed 's/^/  | /'
  balance_refused "v4 v3 v2" || return 1
  # `changes` says what the next start would add, and adds nothing itself.
  "$LN" --data-dir "$D1" changes >"$LC/changes26" 2>&1 || { cat "$LC/changes26"; return 1; }
  sed -n '/set with logosctl/,$p' "$LC/changes26"
  grep -q "policy add-rule .*--contract blockchain_module --method balance" "$LC/changes26" &&
    [ "$(own_count)" = 4 ] || return 1
  stop_run && [ "$LCODE" = 0 ] || return 1
  sed -i.bak '/upload_init/d' "$OWN" && rm "$OWN.bak" && chmod 600 "$OWN"
  launch own26b "$D1"
  ready || return 1
  own_text
  # One line for all versions; what was taken out no longer holds.
  [ "$(own_count)" = 4 ] && [ "$(grep -c -- "--contract blockchain_module --method balance" "$OWN")" = 1 ] &&
    grep -A1 "taken out of config/own-changes" "$LOUT" | grep -q upload_init || return 1
  balance_refused "v4 v3 v2" && info_refused "v4 v3 v2 v1" && [ "$(upload_code)" != NOT_AUTHORISED ] &&
    stop_run && [ "$LCODE" = 0 ]
}
if c26; then
  pass 26 "in force after a start, under v4, v3, v2 and v1; one tried with ctl lasts; one taken out is gone"
else
  fail 26 "$(tail -5 "$LOUT")"
fi
leftover

# --- 27. Lines that name what is not there ------------------------------------
step "check 27: faulty lines are all named and stop the start before anything is set"
c27() {
  local before pid f with
  # What each logosctl gets as arguments, and the rights of the file they name.
  cat >"$LC/logosctl-writes" <<END
#!$(command -v bash)
printf '%s\n' "\$*" >>"$LC/args27"
for a in "\$@"; do
  case \$a in @* | --file=*) ls -l "\${a#*[@=]}" >>"$LC/rights27" ;; esac
done
exec "$P_LOGOSCTL" "\$@"
END
  chmod +x "$LC/logosctl-writes"
  with="LCN_NODE_LOGOSCTL=$LC/logosctl-writes"
  before=$(cksum <"$DC1")
  pid=$(logosd_pid "$D1")
  own_lines "$INFO" \
    "$DENY --contract storage_module --method upload_fil" \
    "$DENY --contract storage_module --provider storage_g9" \
    "$DENY --contract storage_modul" \
    "$DENY --contract blockchain_module:v7" \
    "$DENY --contract rln_module --provider storage" \
    "daemon config module-config blockchain --set log.levle=loud" \
    "daemon config module-config blockchain --set log.level=loud" \
    "daemon config module-config blockchain --patch-json {\"log\": {\"level\": \"loud\"}}" \
    "daemon config module-config blockchain --patch-json {\"log\":{\"level\":[\"loud\"]}}" \
    "daemon config module-config blockchain --set log.level=77777777777777777777777" \
    "daemon config module-config blockchain --set {\"log\":{\"level\":\"loud==\"}}" \
    "$DENY --contract storage_module daemon config module-config blockchain --set log.level=loud"
  launch_inner faulty27 "$D1" "$with"
  await_exit 120
  cat "$LOUT"
  [ "$LCODE" = 1 ] && [ "$(grep -c "^config/own-changes, line\|^lcn-node: config/own-changes, line" "$LOUT")" = 12 ] || return 1
  for f in 3 4 5 6 7 8 9 10 11 12 13 14; do grep -q "own-changes, line $f: " "$LOUT" || { echo "  line $f is not named"; return 1; }; done
  grep -q "nothing was changed" "$LOUT" && ! grep -q "logosd started\|loud\|77777" "$LOUT" &&
    [ "$(cksum <"$DC1")" = "$before" ] && [ "$(logosd_pid "$D1")" = "$pid" ] || return 1
  launch_inner changes27 "$D1" "$with" changes
  await_exit 120
  [ "$LCODE" != 0 ] && [ "$LCODE" != running ] || { echo "  changes ended with $LCODE"; return 1; }
  [ "$(grep -c "own-changes, line" "$LOUT")" = 12 ] && ! grep -q "loud\|77777" "$LOUT" || { cat "$LOUT"; return 1; }
  ! grep "loud\|77777\|module-config" "$LC/args27" && grep -q "policy add-rule" "$LC/args27" &&
    ! ls "$D1/config" | grep "^work" || return 1
  # The same for a line that is right: logosctl gets the whole as a file.
  own_lines "$INFO" "daemon config module-config blockchain --set log.level=warn"
  launch_inner right27 "$D1" "$with" changes
  await_exit 120
  [ "$LCODE" = 0 ] && ! grep "warn" "$LC/args27" "$LOUT" && grep -q "daemon config check @" "$LC/args27" &&
    ! grep -v "^-rw-------" "$LC/rights27" && ! ls "$D1/config" | grep "^work" || { cat "$LOUT"; return 1; }
  # Who else can write the file decides who may do what.
  chmod 644 "$OWN"
  launch rights27 "$D1"
  await_exit 120
  cat "$LOUT"
  [ "$LCODE" = 1 ] && grep -q "chmod 600" "$LOUT" || return 1
  chmod 600 "$OWN"
  sed -i.bak '3s/^/# /' "$OWN" && rm "$OWN.bak" && chmod 600 "$OWN"
  "$LN" --data-dir "$D1" changes || return 1
  run_ready corrected27 "$D1"
}
if c27; then
  pass 27 "12 lines named at once, nothing set, no logosd; no value is shown or an argument; with # before a line the node starts; 0644 is refused"
else
  fail 27 "exit ${LCODE:-?}: $(tail -5 "$LOUT")"
fi
leftover

# --- 28. An upgrade with a node that still runs --------------------------------
step "check 28: upgrade checks the file, and the deny rules of the node, before it stops the node"
cbor_rule() { # a rule as logosctl's JSON has it, in CBOR
  perl -MJSON::PP -e '
    sub head { my ($m, $n) = @_; $n < 24 ? chr($m << 5 | $n) : $n < 256 ? chr($m << 5 | 24) . chr($n) : chr($m << 5 | 25) . pack("n", $n) }
    sub text { head(3, length $_[0]) . $_[0] }
    sub enc {
      my ($v, $k) = @_;
      return head(5, scalar keys %$v) . join("", map { text($_) . enc($v->{$_}, $_) } sort { text($a) cmp text($b) } keys %$v) if ref $v eq "HASH";
      return head(4, scalar @$v) . join("", map { enc($_, $k) } @$v) if ref $v eq "ARRAY";
      $k eq "schema_root" ? head(2, length($v) / 2) . pack("H*", $v) : text($v);
    }
    print enc(decode_json(join("", <STDIN>)), "")'
}
deny28() { # PROVIDER: the rule that refuses storage's contract there, as JSON
  cp "$DC1" "$LC/scratch28.cbor" && lj "$D1" policy add-rule --file "$LC/scratch28.cbor" --kind deny --subject-instance lcn_call \
    --contract "$(jq -r .fingerprint.storage_primary_root "$D1/lcn-node.json")" --action call --provider "$1" 2>/dev/null | jq -c .result.rule
}
c28() {
  local lpid rules28 go28
  own_lines "$DENY --contract storage_module --method upload_fil"
  sed -i.bak 's/^policy/# &/' "$OWN" && rm "$OWN.bak" && chmod 600 "$OWN"
  launch runs28 "$D1"
  ready || return 1
  lpid=$(logosd_pid "$D1")
  orphan
  sed -i.bak 's/^# policy/policy/' "$OWN" && rm "$OWN.bak" && chmod 600 "$OWN"
  launch faulty28 "$D1" upgrade
  await_exit 120
  cat "$LOUT"
  [ "$LCODE" = 1 ] && grep -q "own-changes, line 2: " "$LOUT" && grep -q "The node still runs" "$LOUT" &&
    alive "$lpid" && all_ready "$D1" || return 1
  # Two deny rules that no line can say, since each names an instance that is not there. The second
  # has another scope, which a line can say. Beside them two rules that have to stay.
  own_lines
  jq -cn --argjson a "$(deny28 nowhere)" --argjson b "$(deny28 storage)" '$a | .scopes += $b.scopes' | cbor_rule >"$LC/two28.cbor"
  lj "$D1" policy add-rule --kind deny --subject-instance nobody --contract runtime-control --action call >/dev/null 2>&1 &&
    lj "$D1" policy add-rule "@$LC/two28.cbor" >/dev/null 2>&1 && own_rules 2>/dev/null || return 1
  rules28=$(rules_in "$DC1")
  launch unsaid28 "$D1" upgrade
  await_exit 120
  cat "$LOUT"
  [ "$LCODE" = 1 ] && grep -q "cannot be written into config/own-changes" "$LOUT" && alive "$lpid" || return 1
  # The commands that the message has take these rules away, in their order, and no other.
  sed -n 's/^  lcn-node \(--data-dir .* ctl policy remove-rule .*\)$/\1/p' "$LOUT" >"$LC/remove28"
  [ "$(wc -l <"$LC/remove28")" -eq 2 ] && grep -q "in this order" "$LOUT" &&
    grep -A1 "takes this away too" "$LOUT" | grep -q "^  policy add-rule .*--contract storage_module .*--provider-instance storage" || return 1
  while read -r go28; do
    # shellcheck disable=SC2086
    "$LN" $go28 </dev/null || return 1
  done <"$LC/remove28"
  lj "$D1" policy show --file "$DC1" >"$LC/policy28"
  [ "$(rules_in "$DC1")" = $((rules28 - 2)) ] && ! grep -q "nobody\|nowhere" "$LC/policy28" || return 1
  launch goes28 "$D1" upgrade
  await_exit 180
  cat "$LOUT"
  [ "$LCODE" = 0 ] && ! alive "$lpid" && no_hosts && grep -q "all 7 modules match this build" "$LOUT"
}
if c28; then
  pass 28 "refused twice with the node running on under the same pid; corrected, it goes on"
else
  fail 28 "exit ${LCODE:-?}: $(tail -5 "$LOUT")"
fi
leftover

# --- 29. A deny rule that hides the node from lcn-node -------------------------
step "check 29: a line that keeps lcn-node from seeing that the node is ready"
c29() {
  local t29=$SECONDS m
  own_lines "$DENY --contract delivery_module --method node_state"
  launch hidden29 "$D1"
  await_exit 200
  t29=$((SECONDS - t29))
  cat "$LOUT"
  echo "  the run took $t29 s"
  [ "$LCODE" = 1 ] && grep -q "node_state of delivery_module to lcn_call" "$LOUT" &&
    [ "$(grep -c "line 2: .*--method node_state" "$LOUT")" = 2 ] && [ "$t29" -lt 150 ] && no_hosts || return 1
  # The same for what lcn-node asks as logosctl.
  for m in "list_modules status" "get_readiness module status"; do
    own_lines "policy add-rule --kind deny --subject-instance logosctl --scope runtime-control --method ${m%% *}"
    t29=$SECONDS
    launch hidden29 "$D1"
    await_exit 200
    t29=$((SECONDS - t29))
    grep -A3 "NOT_AUTHORISED" "$LOUT"
    echo "  the run took $t29 s"
    [ "$LCODE" = 1 ] && grep -q "logosd refuses ${m#* } to logosctl" "$LOUT" &&
      grep -q "^  line 2: .*--method ${m%% *}" "$LOUT" && [ "$t29" -lt 60 ] && no_hosts || return 1
  done
  # Without a deny rule of the operator's a refusal has another cause, and lcn-node waits.
  own_lines "daemon config module-config blockchain --set log.level=warn"
  cat >"$LC/logosctl-refuses" <<END
#!$(command -v bash)
case " \$* " in
*" module "*) ;;
*" status "*)
  echo x >>"$LC/refused29"
  if [ "\$(wc -l <"$LC/refused29")" -le 15 ]; then
    echo '{"code":"NOT_AUTHORISED","message":"refused by the test"}'
    exit 1
  fi ;;
esac
exec "$P_LOGOSCTL" "\$@"
END
  chmod +x "$LC/logosctl-refuses"
  launch_inner waits29 "$D1" "LCN_NODE_LOGOSCTL=$LC/logosctl-refuses"
  ready && stop_run && [ "$LCODE" = 0 ] && [ "$(wc -l <"$LC/refused29")" -gt 15 ] || return 1
  own_lines
  run_ready seen29 "$D1"
}
if c29; then
  pass 29 "it stops soon and names the line, also for status and module status; without a deny line it waits"
else
  fail 29 "exit ${LCODE:-?}: $(tail -5 "$LOUT")"
fi
leftover

# --- 30. A value that was set on the running node ------------------------------
step "check 30: a value that was set on the running node lasts, as a line when the configuration changes"
# Each value of blockchain's configuration in hex: a key and its value.
INTERVAL=7570646174655f696e74657276616c191c20 # update_interval: 7200
DEBUG=6c6576656c656465627567                  # level: "debug"
ERROR=6c6576656c656572726f72                  # level: "error"
TRACE=6c6576656c657472616365                  # level: "trace"
in_force() { # INSTANCE HEX...
  local value h i=$1
  shift
  value=$(lj "$D1" config get "$i" | jq -r .result.state.current.value) || return 1
  for h in "$@"; do
    [[ $value == *$h* ]] || { echo "  $h is not in force on $i: $value"; return 1; }
  done
}
stage() { lj "$D1" config stage blockchain "$@" >/dev/null 2>&1 || { echo "  config stage $* is refused"; return 1; }; }
c30() {
  local a=LCN_NODE_BLOCKCHAIN_DEPLOYMENT=$LC/dep30a.yaml b=LCN_NODE_BLOCKCHAIN_DEPLOYMENT=$LC/dep30b.yaml held
  cp "$P_BDEP" "$LC/dep30a.yaml" && cp "$P_BDEP" "$LC/dep30b.yaml" && own_lines || return 1
  # One value still waits when the node stops.
  launch set30 "$D1"
  ready && stage --set time.update_interval=7200 && stop_run && [ "$LCODE" = 0 ] || return 1
  # The deployment file at another path: another value for the same instance.
  launch_inner path30 "$D1" "$a"
  ready || return 1
  cat "$LOUT"
  grep -q "set on the running node: blockchain, time.update_interval" "$LOUT" && ! grep -q 7200 "$LOUT" &&
    [ "$(own_count)" = 1 ] && grep -qx "daemon config module-config blockchain --set time.update_interval=7200" "$OWN" &&
    in_force blockchain "$INTERVAL" || { own_text; return 1; }
  # Another one is in force before the node stops. The same configuration again: it stays by itself.
  stage --set log.level=debug && lj "$D1" module stop blockchain_module --instance blockchain >/dev/null &&
    lj "$D1" module wait blockchain_module --instance blockchain --state unloaded >/dev/null &&
    lj "$D1" module start blockchain_module --instance blockchain >/dev/null &&
    lj "$D1" module wait blockchain_module --instance blockchain --state ready >/dev/null &&
    in_force blockchain "$INTERVAL" "$DEBUG" || return 1
  stop_run && [ "$LCODE" = 0 ] || return 1
  launch_inner same30 "$D1" "$a"
  ready || return 1
  ! grep -q "set on the running node\|set again" "$LOUT" && [ "$(own_count)" = 1 ] &&
    in_force blockchain "$INTERVAL" "$DEBUG" || { cat "$LOUT"; return 1; }
  stop_run && [ "$LCODE" = 0 ] || return 1
  # A reader that fails stops the start, and nothing is set.
  cat >"$LC/logosctl-blind" <<END
#!$(command -v bash)
case " \$* " in *" state show "*)
  echo '{"status":"error","code":"MODULE_ERROR","message":"the store is not readable, says the test"}'
  exit 1 ;;
esac
exec "$P_LOGOSCTL" "\$@"
END
  chmod +x "$LC/logosctl-blind"
  held=$(cksum <"$DC1")
  launch_inner blind30 "$D1" "$b LCN_NODE_LOGOSCTL=$LC/logosctl-blind"
  await_exit 120
  cat "$LOUT"
  [ "$LCODE" = 1 ] && grep -q "cannot be read: .*says the test" "$LOUT" && [ "$(cksum <"$DC1")" = "$held" ] &&
    [ "$(own_count)" = 1 ] && no_hosts || return 1
  # An end after the set and before logosd: the store holds the value that the replaced one gave.
  cat >"$LC/logosctl-ends30" <<END
#!$(command -v bash)
echo "\$*" >>"$LC/args30"
"$P_LOGOSCTL" "\$@" || exit
case " \$* " in *" daemon config set "*) kill -KILL \$PPID ;; esac
END
  chmod +x "$LC/logosctl-ends30"
  launch_inner ends30 "$D1" "$b LCN_NODE_LOGOSCTL=$LC/logosctl-ends30"
  await_exit 120
  cat "$LOUT"
  [ "$LCODE" = 137 ] && [ "$(cksum <"$DC1")" != "$held" ] && [ "$(own_count)" = 2 ] || { own_text; return 1; }
  # No program had a value among its arguments.
  grep -q "state show" "$LC/args30" && ! grep -q "7200\|debug" "$LC/args30" || { cat "$LC/args30"; return 1; }
  # What a start would refuse is no answer to what the node had: not in the session, and not in
  # the newest configuration that was kept.
  perl -0pi -e 's/leveledebug/leveledebux/' "$DC1"
  grep -aq leveledebux "$DC1" || { echo "  the session's configuration has no such level"; return 1; }
  cp "$DC1" "$D1/config/replaced/replaced-configuration-99991231-000000.cbor"
  launch_inner builds30 "$D1" "LCN_NODE_BLOCKCHAIN_DEPLOYMENT=$P_BDEP"
  ready || { cat "$LOUT"; return 1; }
  [ "$(own_count)" = 2 ] && in_force blockchain "$INTERVAL" "$DEBUG" || { cat "$LOUT"; own_text; return 1; }
  # The same key on the node, and then in the file: the file's line is the later one.
  stage --set log.level=trace && stop_run && [ "$LCODE" = 0 ] || return 1
  echo "daemon config module-config blockchain --set log.level=error" >>"$OWN"
  launch_inner file30 "$D1" "$a"
  ready || return 1
  grep -q "and in config/own-changes since then: blockchain, log.level" "$LOUT" && [ "$(own_count)" = 3 ] &&
    in_force blockchain "$INTERVAL" "$ERROR" || { cat "$LOUT"; own_text; return 1; }
  # And the other way round.
  stage --set log.level=trace && stop_run && [ "$LCODE" = 0 ] || return 1
  launch_inner node30 "$D1" "$b"
  ready || return 1
  [ "$(own_count)" = 4 ] && in_force blockchain "$INTERVAL" "$TRACE" || { cat "$LOUT"; own_text; return 1; }
  stop_run && [ "$LCODE" = 0 ] && no_hosts || return 1
  # A line that the module refuses when it starts; corrected, the next start sets it.
  echo "daemon config module-config blockchain --set log.filter=," >>"$OWN"
  launch_inner refused30 "$D1" "$b"
  await_exit 400
  [ "$LCODE" = 1 ] && no_hosts || { cat "$LOUT"; return 1; }
  sed -i.bak 's/log.filter=,$/log.filter=blend=warn/' "$OWN" && rm "$OWN.bak" && chmod 600 "$OWN"
  launch_inner corrected30 "$D1" "$b"
  ready || { cat "$LOUT"; return 1; }
  # filter: "blend=warn"
  [ "$(own_count)" = 5 ] && in_force blockchain "$INTERVAL" "$TRACE" 66696c7465726a626c656e643d7761726e ||
    { cat "$LOUT"; own_text; return 1; }
  # A new line that gives the module what it was given before: the node keeps its own, and
  # that is said once, before the start too.
  stage --set log.level=debug && stop_run && [ "$LCODE" = 0 ] && no_hosts || return 1
  echo "daemon config module-config blockchain --set log.level=trace" >>"$OWN"
  launch_inner asks30 "$D1" "$b" changes
  await_exit 120
  [ "$LCODE" = 0 ] && grep -q "without effect: blockchain, log.level\. " "$LOUT" || { cat "$LOUT"; return 1; }
  launch_inner unheard30 "$D1" "$b"
  ready || { cat "$LOUT"; return 1; }
  grep -q "without effect: blockchain, log.level\. .* ctl config stage blockchain --set log.level=…\. " "$LOUT" && [ "$(own_count)" = 6 ] &&
    in_force blockchain "$INTERVAL" "$DEBUG" || { cat "$LOUT"; own_text; return 1; }
  stop_run && [ "$LCODE" = 0 ] && no_hosts || return 1
  launch_inner once30 "$D1" "$b"
  ready && ! grep -q "without effect" "$LOUT" && in_force blockchain "$DEBUG" || { cat "$LOUT"; return 1; }
  # What the message says takes it back.
  stage --set log.level=trace && stop_run && [ "$LCODE" = 0 ] && no_hosts || return 1
  launch_inner back30 "$D1" "$b"
  ready && in_force blockchain "$INTERVAL" "$TRACE" || { cat "$LOUT"; return 1; }
  stop_run && [ "$LCODE" = 0 ] && no_hosts || return 1
  # Without the lines the build's values are back.
  own_lines
  launch clean30 "$D1"
  ready && ! in_force blockchain "$INTERVAL" >/dev/null && stop_run && [ "$LCODE" = 0 ] && no_hosts
}
if c30; then
  pass 30 "it holds over a new path, an ended start and a second change; the later of file and node holds, and a line without effect is named; a blind reader sets nothing"
else
  fail 30 "exit ${LCODE:-?}: $(tail -5 "$LOUT")"
fi
leftover

# --- 31. A permission that was taken away --------------------------------------
step "check 31: upgrade stops before it moves a module that has no permission to start"
c31() {
  local out lpid held bc=LCN_NODE_BLOCKCHAIN_MODULE=$LC/bc31
  local may="policy add-rule --subject-instance logosctl --scope runtime-control --method update_permission_settings"
  cp -R "$P_BPKG" "$LC/bc31" && chmod -R u+w "$LC/bc31" || return 1
  echo '; check 31' >>"$LC/bc31/share/logos-blockchain-module/blockchain_config.cddl"
  own_lines "$may"
  launch perm31 "$D1"
  ready || return 1
  out=$(lj "$D1" permissions set blockchain --clear 2>&1) || { echo "  permissions set: $out"; return 1; }
  lpid=$(logosd_pid "$D1")
  held=$(cksum <"$DC1")
  orphan
  # Asked while the node runs: it goes on.
  launch_inner live31 "$D1" "$bc" upgrade
  await_exit 120
  cat "$LOUT"
  [ "$LCODE" = 1 ] && grep -q "blockchain has not the permission" "$LOUT" && grep -q "The node still runs" "$LOUT" &&
    ! grep -q "That needs this line" "$LOUT" && alive "$lpid" || return 1
  "$LN" --data-dir "$D1" stop && no_hosts || return 1
  # The command needs the rule, so without the line the message has it.
  own_lines
  launch_inner stopped31 "$D1" "$bc" upgrade
  await_exit 120
  cat "$LOUT"
  [ "$LCODE" = 1 ] && grep -q "blockchain has not the permission" "$LOUT" && ! grep -q "logosd started" "$LOUT" &&
    grep -q "That needs this line in config/own-changes, and a start with it: $may\$" "$LOUT" &&
    [ "$(cksum <"$DC1")" = "$held" ] && [ -d "$D1/session/state/modules/blockchain" ] || return 1
  # A start of the build from before says it at once, and the command in the message helps.
  own_lines "$may"
  launch again31 "$D1"
  await_line "blockchain has not the permission" 60 && await_line "logosd started" 60 || { cat "$LOUT"; return 1; }
  # shellcheck disable=SC2046
  for i in $(seq 1 60); do
    "$LN" $(sed -n 's/.*runs: lcn-node \(--data-dir .* --host-ambient\)$/\1/p' "$LOUT") >/dev/null 2>&1 && break
    sleep 1
  done
  grep -q "^lcn-node waits 300 s for the modules" "$LOUT" || { cat "$LOUT"; return 1; }
  # shellcheck disable=SC2046
  "$LN" $(sed -n 's/^Then start it: lcn-node //p' "$LOUT") >/dev/null || { cat "$LOUT"; return 1; }
  ready 400 || { cat "$LOUT"; return 1; }
  stop_run && [ "$LCODE" = 0 ] && no_hosts || return 1
  own_lines
  run_ready quiet31 "$D1" && ! grep -q "has not the permission" "$LOUT" || return 1
  # logosd moves no state without the lock files of the hosts. The configuration from
  # before is set again, and a start makes them, as the message says.
  held=$(cksum <"$DC1")
  rm "$D1"/session/work/hosts/*.lock || return 1
  launch_inner nolock31 "$D1" "$bc" upgrade
  await_exit 400
  cat "$LOUT"
  [ "$LCODE" = 1 ] && grep -q "nothing was moved, .* a lock file that is gone" "$LOUT" &&
    [ "$(cksum <"$DC1")" = "$held" ] && [ -d "$D1/session/state/modules/blockchain" ] && no_hosts || return 1
  run_ready locks31 "$D1" && ls "$D1"/session/work/hosts/*.lock
}
if c31; then
  pass 31 "refused before and after the stop, nothing moved; the build from before names it, and is ready with the permission given back; without the lock files nothing is moved"
else
  fail 31 "exit ${LCODE:-?}: $(tail -5 "$LOUT")"
fi
leftover

# --- 19. State-preserving upgrade (state_transfers) ---------------------------
step "check 19: lcn-node upgrade with another library and another configuration declaration"
c19() {
  local k19 own kept t19 added=no
  k19=$(ksum "$D1") && [ -n "$k19" ] || return 1
  # Set on the running node, and nowhere else.
  launch set19 "$D1"
  ready && stage --set time.update_interval=7200 && stop_run && [ "$LCODE" = 0 ] || return 1
  [ -s "$D1/session/state/modules/blockchain/spends.cbor" ] || { echo "  no spends.cbor"; return 1; }
  # The configuration binding holds the schema's text, so another comment is another
  # binding, which only a new instance can have (CONFIGURATION l.145, l.255). Another
  # commitment needs a library built for it: the module refuses a value of any other.
  echo '; upgrade check' >>"$LC/bc-changed/share/logos-blockchain-module/blockchain_config.cddl"
  printf 'lc-upgrade-canary' >"$D1/session/state/modules/blockchain/upgrade_canary.txt"
  # A taken port stops the upgrade before it writes anything. (It used to stop
  # it after the new instances were set, and the next upgrade dropped the move.)
  local held_before held_after holder
  held_before=$(cksum <"$D1/config/daemon-config.cbor")
  perl -MIO::Socket::INET -e '
    my $s = IO::Socket::INET->new(LocalAddr => "127.0.0.1", LocalPort => $ARGV[0], Proto => "udp")
      or die "bind: $!";
    sleep 120;' "$port" &
  holder=$!
  sleep 1
  launch_inner upgport19 "$D1" "LCN_NODE_BLOCKCHAIN_MODULE=$LC/bc-changed" upgrade
  await_exit 120
  kill "$holder" 2>/dev/null
  wait "$holder" 2>/dev/null
  cat "$LOUT"
  [ "$LCODE" = 1 ] || return 1
  grep -q "swarm port $port on 127.0.0.1 is taken" "$LOUT" || return 1
  held_after=$(cksum <"$D1/config/daemon-config.cbor")
  [ "$held_before" = "$held_after" ] || return 1
  # The operator's own: two deny rules and a setting in the file, and on the node one more, for
  # each version that has `balance`, beside the two of `own_rules`.
  own=$(rules_in "$DC1") && [ "$own" -gt 0 ] || return 1
  own_lines "$UPLOAD" "$INFO --provider blockchain" \
    "daemon config module-config blockchain --set log.level=warn" || return 1
  own_rules --file "$DC1" 2>/dev/null || return 1
  # shellcheck disable=SC2086
  lj "$D1" $BALANCE --provider blockchain --file "$DC1" >/dev/null 2>&1 || return 1
  [ "$(rules_in "$DC1")" = $((own + 5)) ] || return 1
  launch_inner upgrade19 "$D1" "LCN_NODE_BLOCKCHAIN_MODULE=$LC/bc-changed" upgrade
  # And the same rules again, to the logosd that runs for the upgrade.
  t19=$SECONDS
  while kill -0 "$LPID" 2>/dev/null && [ $((SECONDS - t19)) -lt 300 ]; do
    if grep -q "logosd started" "$LOUT" && own_rules >/dev/null 2>&1; then
      added=yes
      break
    fi
    sleep 0.2
  done
  echo "  rules added to the upgrade's logosd: $added, $((SECONDS - t19)) s after its start"
  await_exit 400 || return 1
  cat "$LOUT"
  [ "$LCODE" = 0 ] && [ "$added" = yes ] || return 1
  # The allow is named, at each of the two sets. (Check 20: what an upgrade itself
  # sets is not a change by hand.) The deny rules are in the file now, that for
  # `balance` as one line for all versions; the rules: four and one from the lines
  # that were there, one for openmetrics and three for `balance`.
  [ "$(grep -c "changed by hand" "$LOUT")" = 2 ] && [ "$(grep -cF "$GONE" "$LOUT")" = 2 ] &&
    grep -q "the configuration, after the upgrade:" "$LOUT" || return 1
  kept=$(sed -n 's/.* ctl policy show --file //p' "$LOUT" | tail -1)
  [ "$(rules_in "$kept")" = $((own + 10)) ] && [ "$(rules_in "$DC1")" = $((own + 9)) ] || return 1
  [ "$(own_count)" = 6 ] && [ "$(grep -c -- "--contract blockchain_module --method balance" "$OWN")" = 1 ] &&
    grep -q "set on the running node: blockchain_g2, time.update_interval" "$LOUT" &&
    grep -q "declares the configuration of blockchain_g2 anew. .*: log.level, time.update_interval$" "$LOUT" ||
    { own_text; return 1; }
  grep -q "blockchain_module: blockchain -> blockchain_g2 (state_transfers mode=move)" "$LOUT" || return 1
  [ "$(cat "$D1/session/state/modules/blockchain_g2/upgrade_canary.txt")" = "lc-upgrade-canary" ] || return 1
  [ "$(jq -r .instances.blockchain "$D1/lcn-node.json")" = "blockchain_g2" ] || return 1
  [ ! -e "$D1/session/state/modules/blockchain" ] || { echo "  the old state directory is still there"; return 1; }
  [ "$(ksum "$D1" blockchain_g2)" = "$k19" ] || { echo "  the keystore changed"; return 1; }
  launch_inner afterupg19 "$D1" "LCN_NODE_BLOCKCHAIN_MODULE=$LC/bc-changed"
  ready 400 || return 1
  devnet_keys "$D1" || return 1
  spend_kept || { echo "  the spend's record is lost"; return 1; }
  # The lines name `blockchain`, and hold on blockchain_g2.
  info_refused "v4 v3 v2 v1" && balance_refused "v4 v3 v2" && upload_refused && level_warns blockchain_g2 &&
    in_force blockchain_g2 "$INTERVAL" || return 1
  stop_run && [ "$LCODE" = 0 ] && no_hosts
}
if c19; then
  pass 19 "upgrade moved blockchain -> blockchain_g2 with its keystore, spend record & canary, next run ready, own deny rules in force"
else
  fail 19 "$(tail -5 "$LOUT")"
fi
leftover

# --- 20. An upgrade that fails after the move is continued by the next one ----
step "check 20: an upgrade that fails after moving the state is continued"
c20() {
  # A library the host cannot load: the move is applied before anything starts,
  # then the start fails.
  cp -R "$P_BPKG" "$LC/bc-broken"
  chmod -R u+w "$LC/bc-broken"
  printf 'not a library' >"$LC/bc-broken/lib/liblogos_blockchain_module.$EXT"
  launch_inner broken20 "$D1" "LCN_NODE_BLOCKCHAIN_MODULE=$LC/bc-broken" upgrade
  await_exit 400
  cat "$LOUT"
  [ "$LCODE" = 1 ] || return 1
  grep -q "blockchain_g2 -> blockchain_g3 (state_transfers mode=move)" "$LOUT" || return 1
  ! grep -q "by hand\|policy rule \|policy rules " "$LOUT" || return 1
  [ -f "$D1/session/state/modules/blockchain_g3/upgrade_canary.txt" ] || return 1
  # The build that made the directory is told to continue, not to start over.
  launch_inner oldbuild20 "$D1" "LCN_NODE_BLOCKCHAIN_MODULE=$LC/bc-changed"
  await_exit 120
  [ "$LCODE" = 1 ] || return 1
  grep -q "an upgrade did not finish" "$LOUT" || return 1
  # The next upgrade moves the state on from where the first left it.
  launch_inner again20 "$D1" "LCN_NODE_BLOCKCHAIN_MODULE=$LC/bc-changed" upgrade
  await_exit 400
  cat "$LOUT"
  [ "$LCODE" = 0 ] || return 1
  grep -q "blockchain_g3 -> blockchain_g4 (state_transfers mode=move)" "$LOUT" || return 1
  # The session holds what the first upgrade set, and lcn-node.json another hash.
  ! grep -q "by hand\|policy rule \|policy rules " "$LOUT" || return 1
  [ "$(cat "$D1/session/state/modules/blockchain_g4/upgrade_canary.txt")" = "lc-upgrade-canary" ] || return 1
  [ "$(jq -r .instances.blockchain "$D1/lcn-node.json")" = "blockchain_g4" ] || return 1
  launch_inner afterupg20 "$D1" "LCN_NODE_BLOCKCHAIN_MODULE=$LC/bc-changed"
  ready 400 || return 1
  devnet_keys "$D1" && info_refused "v4 v3 v2 v1" && [ "$(own_count)" = 6 ] || return 1
  # Taken over at the first upgrade, and there after the next ones too.
  level_warns blockchain_g4 && in_force blockchain_g4 "$INTERVAL" || return 1
  stop_run && [ "$LCODE" = 0 ] && no_hosts
}
if c20; then
  pass 20 "the next upgrade moved blockchain_g3 -> blockchain_g4 with the keystore and canary"
else
  fail 20 "$(tail -5 "$LOUT")"
fi
leftover

# --- 25. An upgrade that ends just before it writes lcn-node.json --------------
step "check 25: an upgrade ended between its last set and lcn-node.json"
diag_names() { # the blockchain instances that the readable copy names
  grep -o '"blockchain_g[0-9]*"' "$D1/config/daemon-config.diag" | tr -d '"' | sort -u | tr '\n' ' ' | sed 's/ $//'
}
c25() {
  local bc=LCN_NODE_BLOCKCHAIN_MODULE=$LC/bc-third
  cp -R "$LC/bc-changed" "$LC/bc-third"
  chmod -R u+w "$LC/bc-third"
  echo '; a third one' >>"$LC/bc-third/share/logos-blockchain-module/blockchain_config.cddl"
  # logosctl, which ends the launcher after the upgrade's second and last set.
  cat >"$LC/logosctl-ends" <<END
#!$(command -v bash)
"$P_LOGOSCTL" "\$@" || exit
case " \$* " in *" daemon config set "*)
  echo set >>"$LC/sets25"
  if [ "\$(grep -c set "$LC/sets25")" = 2 ]; then kill -KILL \$PPID; fi ;;
esac
END
  chmod +x "$LC/logosctl-ends"
  launch_inner ended25 "$D1" "$bc LCN_NODE_LOGOSCTL=$LC/logosctl-ends" upgrade
  await_exit 400
  cat "$LOUT"
  [ "$LCODE" = 137 ] && grep -q "blockchain_g4 -> blockchain_g5 (state_transfers mode=move)" "$LOUT" &&
    ! grep -q "upgrade: complete" "$LOUT" && no_hosts || return 1
  # The state and the configuration are the new build's; lcn-node.json and the
  # readable copy are not.
  [ -f "$D1/session/state/modules/blockchain_g5/upgrade_canary.txt" ] &&
    [ "$(jq -r .instances.blockchain "$D1/lcn-node.json")" = "blockchain_g4" ] &&
    [ "$(diag_names)" = "blockchain_g4" ] || return 1
  launch_inner refused25 "$D1" "$bc"
  await_exit 120
  [ "$LCODE" = 1 ] && grep -q "this build is not the one that made" "$LOUT" || return 1
  # What that refusal says to run puts it right.
  launch_inner again25 "$D1" "$bc" upgrade
  await_exit 120
  cat "$LOUT"
  [ "$LCODE" = 0 ] && grep -q "all 7 modules match this build" "$LOUT" &&
    grep -q "lcn-node.json named another build or other instances" "$LOUT" &&
    [ "$(jq -r .instances.blockchain "$D1/lcn-node.json")" = "blockchain_g5" ] &&
    [ "$(diag_names)" = "blockchain_g5" ] || { echo "  the readable copy names: $(diag_names)"; return 1; }
  launch_inner after25 "$D1" "$bc"
  ready 400 || return 1
  ! grep -q "by hand\|set again" "$LOUT" && devnet_keys "$D1" || return 1
  [ "$(cat "$D1/session/state/modules/blockchain_g5/upgrade_canary.txt")" = "lc-upgrade-canary" ] || return 1
  stop_run && [ "$LCODE" = 0 ] && no_hosts
}
if c25; then
  pass 25 "the next upgrade wrote lcn-node.json; next run ready with the moved state"
else
  fail 25 "exit ${LCODE:-?}: $(tail -5 "$LOUT")"
fi
leftover

# --- 17. reset ----------------------------------------------------------------
step "check 17: reset"
c17() {
  local plain=$LC/plain out=$LC/runs/reset.out
  mkdir -p "$plain"
  echo mine >"$plain/mine.txt"
  "$LN" --data-dir "$plain" reset --yes >"$out" 2>&1 && return 1
  cat "$out"
  grep -q "holds no lcn-node marker" "$out" && [ -e "$plain/mine.txt" ] || return 1
  launch resetwhile "$D9"
  ready || return 1
  "$LN" --data-dir "$D9" reset --yes >"$out" 2>&1 && return 1
  cat "$out"
  grep -q "another lcn-node (pid $LPID) runs on" "$out" && [ -e "$D9/lcn-node.json" ] || return 1
  stop_run && [ "$LCODE" = 0 ] || return 1
  echo no | "$LN" --data-dir "$D9" reset >"$out" 2>&1 && return 1
  cat "$out"
  grep -q "not confirmed" "$out" && [ -e "$D9/lcn-node.json" ] || return 1
  echo mine >"$D9/mine.txt"
  echo reset | "$LN" --data-dir "$D9" reset >"$out" 2>&1 || { cat "$out"; return 1; }
  cat "$out"
  grep -q "config/own-changes, your own rules and settings" "$out" || return 1
  [ "$(ls -A "$D9")" = mine.txt ] || { ls -A "$D9"; return 1; }
  "$LN" --data-dir "$D1" reset --yes >"$out" 2>&1 || { cat "$out"; return 1; }
  cat "$out"
  [ ! -e "$D1" ]
}
if c17; then
  pass 17 "refused without marker and while running; unconfirmed: nothing; confirmed: only its entries"
else
  fail 17 "see above"
fi
leftover

# --- Summary ------------------------------------------------------------------
step "the checks"
n=0
for i in $(seq 1 31); do
  r=${RESULT[$i]:-not run}
  [ "$r" = pass ] && n=$((n + 1))
  printf '%2d  %s\n' "$i" "$r"
done
echo "$n/31 passed (total $((SECONDS - T0))s)"
[ $n = 31 ] || die "$((31 - n)) check(s) did not pass"
echo "LAUNCHER_CHECK_ALL_OK"
