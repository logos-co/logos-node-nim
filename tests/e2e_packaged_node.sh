#!/usr/bin/env bash
# End-to-end packaged node verification for lcn-node v0.5.0 (N-6b + pack-all + lcn-pkg pack/catalog-from):
#   Dev-signed .lgx producer (`pack-all` backed by `lcn-pkg pack` + `lcn-pkg catalog-from`)
#   + 2-node loopback Storage seeder (seeder storage_module -> node storage_module over lcn.storage_fetch)
#   + logos_package_manager + Step 5-8 configured & runtime package-backed modules.
#
# Verifies:
#   1. Dev SLH-DSA-SHA2-192s keygen (`lcn-pkg keygen`), one-command `pack-all` producing
#      all 10 non-Storage Logos Core `.lgx` bundles (`logos.lez_rln`, `logos.rln`,
#      `logos.membership_alloc`, `logos.delivery`, `logos.blockchain`, `logos.openmetrics`,
#      `logos.chat`, `logos.membership_allocation`, `logos.lez_core`, `logos.lez_indexer`),
#      plus `--stage-only` smoke tests (configured `openmetrics` and zero-config `lez_core`)
#      and `lcn-pkg verify` on every single `.lgx` archive!
#   2. Loopback Storage seeder (storage_module) serving uploaded .lgx archives and
#      canonical catalogs built with `lcn-pkg catalog-from` over libp2p loopback.
#   3. Node init with `--development` + development trust anchor (`logosctl trust`),
#      PM starting without waiting on Storage, configured package-backed `lez_rln`
#      starting in `prerequisite-unavailable` (D7) while keeping `requested` intent.
#   4. Catalog acquisition over `lcn.storage_fetch`, `logosctl package install --progress`,
#      `logosctl package list`, automatic D7 recovery of `lez_rln` to `ready` via fresh
#      5-8 handoff, verified package & signer in `module summary`, and live `wallet_status`.
#   5. Dynamic runtime `logosctl module create <mod> --package <pkg>@<ver>` (D1 form (b)
#      + Option 2 auto-grants, no operator policy rules, no restart) for `rln_module`,
#      `membership_allocation_client_module`, and `delivery_module`, with live RPC calls!
#   6. Restart persistence (item 18 / TF-44): clean W3-S `daemon stop --wait`, restart,
#      PM kept catalog, fresh handoffs, state canary preserved, runtime pin replay.
#   7. Live update (`logos.lez_rln` 0.5.0 -> 0.5.1 via `lcn-pkg catalog-from` seq 2 +
#      `package update`), RUN-0997 (running 0.5.0 instance untouched), retire with no
#      revocation on retirement (Option 2 auto-grants stay, G728), `package remove`, and
#      replacement instance `lez_rln_v2` (0.5.1) + `state_transfers`.
#   8. Release-flavour check (item 19): second session with development switch OFF refuses
#      the dev-signed anchor/package cleanly (`signature-verification-failed`).

set -euo pipefail

LOGOSD="${LCN_LOGOSD_BIN:?set LCN_LOGOSD_BIN to bin/logosd}"
LOGOSCTL="${LCN_LOGOSCTL_BIN:?set LCN_LOGOSCTL_BIN to bin/logosctl}"
LCN_PKG="${LCN_PKG_BIN:?set LCN_PKG_BIN to bin/lcn-pkg}"
LCN_PACK="${LCN_PACK_BIN:?set LCN_PACK_BIN to bin/lcn-pack}"
PACK_ALL="${LCN_PACK_ALL_BIN:?set LCN_PACK_ALL_BIN to bin/pack-all}"
WORK="${LCN_PKG_E2E_DIR:-/tmp/lcn/pkg}"
RLN_REG="logos:devnet:0000000000000000000000000000000000000000000000000000000000000001"
T0=$SECONDS

SEEDER="$WORK/seeder"
NODE="$WORK/node"
REL="$WORK/rel"
PKG_DIR="$WORK/pkgs"
STAGE_DIR="$WORK/stage"

SEEDER_PID=0
NODE_PID=0
REL_PID=0
ALL_LOGOSD_PIDS=()

step() { printf '\n=== [+%ds] %s ===\n' "$((SECONDS - T0))" "$*"; }
die() { echo "N6B E2E FAIL: $*" >&2; exit 1; }

# Each `package install` / `package update` prints its wall time, pass or fail: the evidence on whether
# the Package Manager's module thread stalls in route work (logos-core-nim tier5-plans/core-pm-stop-red.md).
now_ms() { date +%s%3N; }
pkg_time() { # pkg_time WHAT T0_MS EXIT
  echo "  [time] package $1: $(($(now_ms) - $2)) ms, exit $3"
}

alive() { [ "${1:-0}" -gt 0 ] && kill -0 "$1" 2>/dev/null; }

hosts_of() {
  local p="$1"
  [ "${p:-0}" -gt 0 ] && pgrep -fx "logos-module-host --parent=$p" || true
}

wait_no_hosts() {
  local p="$1" i
  for i in $(seq 1 150); do
    [ -z "$(hosts_of "$p")" ] && return 0
    sleep 0.1
  done
  return 1
}

sctl() { "$LOGOSCTL" --session-dir "$SEEDER" --timeout 120000 "$@"; }
nctl() { "$LOGOSCTL" --session-dir "$NODE" --timeout 120000 "$@"; }
rctl() { "$LOGOSCTL" --session-dir "$REL" --timeout 120000 "$@"; }

stop_daemon() {
  local name="$1" sess="$2" pid="$3"
  if ! alive "$pid"; then
    return 0
  fi
  "$LOGOSCTL" --session-dir "$sess" --timeout 60000 daemon stop --wait >/dev/null 2>&1 || true
  local i
  for i in $(seq 1 150); do
    alive "$pid" || break
    sleep 0.1
  done
  if alive "$pid"; then
    kill -TERM "$pid" 2>/dev/null || true
    sleep 1
    alive "$pid" && kill -KILL "$pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true
  wait_no_hosts "$pid" || die "$name still has Module Hosts after stop: $(hosts_of "$pid")"
}

cleanup() {
  local rc=$?
  # A failed run leaves nothing behind (the Nix sandbox goes), so print every daemon's log (logosd and
  # its Module Hosts) before stopping them.
  if [ "$rc" -ne 0 ]; then
    local f
    for f in "$WORK"/*.err; do
      [ -f "$f" ] || continue
      echo "--- $f (last 2000 lines) ---" >&2
      tail -n 2000 "$f" >&2
    done
  fi
  stop_daemon "release-node" "$REL" "$REL_PID" || true
  stop_daemon "packaged-node" "$NODE" "$NODE_PID" || true
  stop_daemon "seeder" "$SEEDER" "$SEEDER_PID" || true
}
trap cleanup EXIT

start_daemon() {
  local sess="$1" logfile="$2"
  "$LOGOSD" --session-dir "$sess" >"$logfile.out" 2>"$logfile.err" &
  local pid=$!
  ALL_LOGOSD_PIDS+=("$pid")
  local i
  for i in $(seq 1 300); do
    if "$LOGOSCTL" --session-dir "$sess" --timeout 10000 status >/dev/null 2>&1; then
      echo "$pid"
      return 0
    fi
    if ! alive "$pid"; then
      echo "--- $logfile.err ---" >&2
      cat "$logfile.err" >&2
      die "logosd ($sess) exited prematurely"
    fi
    sleep 0.1
  done
  echo "--- $logfile.err ---" >&2
  tail -n 60 "$logfile.err" >&2
  die "logosd ($sess) did not answer status"
}

module_rec() {
  local sess="$1" inst="$2"
  "$LOGOSCTL" --session-dir "$sess" --json --timeout 30000 module ls |
    jq -c --arg i "$inst" '.result.modules[] | select(.instance == $i)'
}

wait_state() {
  local sess="$1" inst="$2" want="$3" timeout="${4:-120}" logerr="${5:-}" i st
  for i in $(seq 1 $((timeout * 5))); do
    st=$(module_rec "$sess" "$inst" | jq -r '.state // empty')
    if [ "$st" = "$want" ]; then
      return 0
    fi
    sleep 0.2
  done
  echo "  current module ls for $sess:" >&2
  "$LOGOSCTL" --session-dir "$sess" --text module ls >&2 || true
  [ -n "$logerr" ] && [ -f "$logerr" ] && { echo "--- $logerr tail ---" >&2; tail -n 60 "$logerr" >&2; }
  die "instance $inst in $sess did not reach state '$want' within ${timeout}s (last='$st')"
}

upload_to_seeder() {
  local path="$1"
  local r
  r=$(sctl --json call storage_module storage.upload_file "path=$path" advertise=true)
  [ "$(printf '%s' "$r" | jq -r .status)" = "ok" ] || die "seeder upload_file($path) failed: $r"
  local cid loc
  cid=$(printf '%s' "$r" | jq -r '.result.cid // empty')
  loc=$(printf '%s' "$r" | jq -r '.result.locator // empty')
  [ -n "$cid" ] && [ -n "$loc" ] || die "seeder upload_file($path) missing cid/locator: $r"
  printf '%s %s\n' "$cid" "$loc"
}

rm -rf "$WORK"
mkdir -p "$PKG_DIR" "$STAGE_DIR"

# --- 1. One-command `pack-all` (lcn-pkg pack) for all 10 non-Storage modules --
step "1. Produce & verify all 10 non-Storage .lgx bundles via pack-all (lcn-pkg pack)"
KEY_OUT=$("$LCN_PKG" keygen --out:"$WORK/dev.key")
DEV_PUB=$(printf '%s\n' "$KEY_OUT" | sed -n 's/^public key: //p')
[ "${#DEV_PUB}" -eq 96 ] || die "unexpected keygen output: $KEY_OUT"
echo "  generated SLH-DSA-SHA2-192s dev key (pub=${DEV_PUB:0:16}...)"

cat >"$WORK/dev-trust.json" <<EOF
{
  "anchors": [
    {
      "kid": "dev",
      "public_key": "$DEV_PUB",
      "packages": [
        "logos.blockchain",
        "logos.chat",
        "logos.delivery",
        "logos.lez_core",
        "logos.lez_indexer",
        "logos.lez_rln",
        "logos.membership_alloc",
        "logos.membership_allocation",
        "logos.openmetrics",
        "logos.rln"
      ]
    }
  ]
}
EOF

# Pack all 10 non-Storage Logos Core modules in one command!
"$PACK_ALL" --key "$WORK/dev.key" --kid dev --out "$PKG_DIR" --version 0.5.0

# Verify every single one of the 10 .lgx bundles against dev-trust.json!
for pkg in logos.lez_rln logos.rln logos.membership_alloc logos.delivery logos.blockchain logos.openmetrics logos.chat logos.membership_allocation logos.lez_core logos.lez_indexer; do
  lgx="$PKG_DIR/${pkg}-0.5.0.lgx"
  [ -f "$lgx" ] || die "pack-all did not produce $lgx"
  "$LCN_PKG" verify "$lgx" --trust:"$WORK/dev-trust.json" >/dev/null
  sz=$(wc -c <"$lgx" | tr -d ' ')
  echo "  verified $pkg@0.5.0 ($sz bytes): $lgx"
done

# Also test --stage-only on a configured module (openmetrics) and zero-config module (lez_core),
# and pack logos.lez_rln@0.5.1 for live update!
"$PACK_ALL" --stage-only "$STAGE_DIR" --version 0.5.0 --modules openmetrics,lez_core >/dev/null
[ -f "$STAGE_DIR/logos.openmetrics-0.5.0/manifest.cbor" ] || die "--stage-only missing openmetrics manifest.cbor"
[ -d "$STAGE_DIR/logos.openmetrics-0.5.0/variants" ] || die "--stage-only missing openmetrics variants/"
[ -f "$STAGE_DIR/logos.lez_core-0.5.0/manifest.cbor" ] || die "--stage-only missing lez_core manifest.cbor"
[ -d "$STAGE_DIR/logos.lez_core-0.5.0/variants" ] || die "--stage-only missing lez_core variants/"
if find "$STAGE_DIR/logos.lez_core-0.5.0/variants" -maxdepth 2 -type d -name config | grep -q .; then
  die "--stage-only lez_core must NOT emit variants/*/config (zero-config module)"
fi
echo "  verified pack-all --stage-only produced manifest.cbor + variants/ (and zero config/ for lez_core)"

"$PACK_ALL" --key "$WORK/dev.key" --kid dev --out "$PKG_DIR" --version 0.5.1 --modules lez_rln --log-level debug >/dev/null
"$LCN_PKG" verify "$PKG_DIR/logos.lez_rln-0.5.1.lgx" --trust:"$WORK/dev-trust.json" >/dev/null
echo "  verified logos.lez_rln@0.5.1 for live update phase"

# --- 2. Start loopback Storage seeder & upload v1 packages + catalog-from v1 --
step "2. Start loopback Storage seeder and upload v1 .lgx archives + catalog-from v1"
"$LCN_PACK" seeder-config --import-root "$PKG_DIR" --out "$WORK/seeder-config.cbor" >/dev/null
sctl init --config "@$WORK/seeder-config.cbor" >/dev/null
SEEDER_PID=$(start_daemon "$SEEDER" "$WORK/seeder-logosd")
wait_state "$SEEDER" storage ready 60 "$WORK/seeder-logosd.err"

for _ in $(seq 1 50); do
  sr=$(sctl --json call storage_module storage.status | jq -r '.result.readiness // empty')
  [ "$sr" = "ready" ] && break
  sleep 0.2
done
[ "$sr" = "ready" ] || die "seeder storage did not reach readiness=ready (got '$sr')"

SEEDER_SPR=$(sctl --json call storage_module storage.spr | jq -r '.result.spr // empty')
[ -n "$SEEDER_SPR" ] || die "could not obtain seeder SPR"
echo "  seeder storage ready (pid=$SEEDER_PID, spr=${SEEDER_SPR:0:32}...)"

read -r LEZ050_CID LEZ050_LOC < <(upload_to_seeder "$PKG_DIR/logos.lez_rln-0.5.0.lgx")
read -r RLN050_CID RLN050_LOC < <(upload_to_seeder "$PKG_DIR/logos.rln-0.5.0.lgx")
read -r MAC050_CID MAC050_LOC < <(upload_to_seeder "$PKG_DIR/logos.membership_alloc-0.5.0.lgx")
read -r DEL050_CID DEL050_LOC < <(upload_to_seeder "$PKG_DIR/logos.delivery-0.5.0.lgx")
read -r LZC050_CID LZC050_LOC < <(upload_to_seeder "$PKG_DIR/logos.lez_core-0.5.0.lgx")
echo "  uploaded logos.lez_rln@0.5.0          cid=$LEZ050_CID"
echo "  uploaded logos.rln@0.5.0              cid=$RLN050_CID"
echo "  uploaded logos.membership_alloc@0.5.0 cid=$MAC050_CID"
echo "  uploaded logos.delivery@0.5.0         cid=$DEL050_CID"
echo "  uploaded logos.lez_core@0.5.0         cid=$LZC050_CID"

CAT1_OUT=$("$LCN_PKG" catalog-from \
  --storage:main \
  --sequence:1 \
  --entry:"$PKG_DIR/logos.lez_rln-0.5.0.lgx=$LEZ050_LOC" \
  --entry:"$PKG_DIR/logos.rln-0.5.0.lgx=$RLN050_LOC" \
  --entry:"$PKG_DIR/logos.membership_alloc-0.5.0.lgx=$MAC050_LOC" \
  --entry:"$PKG_DIR/logos.delivery-0.5.0.lgx=$DEL050_LOC" \
  --entry:"$PKG_DIR/logos.lez_core-0.5.0.lgx=$LZC050_LOC" \
  --out:"$PKG_DIR/catalog-v1.cbor")
CAT1_DIGEST=$(printf '%s\n' "$CAT1_OUT" | sed -n 's/^digest: //p')
[ "${#CAT1_DIGEST}" -eq 64 ] || die "unexpected catalog-from v1 output: $CAT1_OUT"
read -r CAT1_CID CAT1_LOC < <(upload_to_seeder "$PKG_DIR/catalog-v1.cbor")
echo "  uploaded catalog v1 via catalog-from (seq=1, cid=$CAT1_CID, digest=${CAT1_DIGEST:0:16}...)"

# --- 3. Initialize packaged node (dev trust anchor) & verify cold start + D7 --
step "3. Init packaged node (dev trust anchor), cold start & D7 prerequisite-unavailable"
"$LCN_PACK" node-config \
  --bootstrap-spr "$SEEDER_SPR" \
  --catalog-locator "$CAT1_LOC" \
  --catalog-digest "$CAT1_DIGEST" \
  --lez-version 0.5.0 \
  --allow-runtime-pins \
  --out "$WORK/node-v1.cbor" >/dev/null

nctl init --config "@$WORK/node-v1.cbor" --development >/dev/null
nctl trust anchor add --kid dev --key "$DEV_PUB" --development \
  logos.lez_rln logos.rln logos.membership_alloc logos.delivery logos.lez_core >/dev/null

TRUST_JSON=$(nctl --json trust show)
[ "$(printf '%s' "$TRUST_JSON" | jq -r '.result.development')" = "true" ] ||
  die "expected development=true in trust show: $TRUST_JSON"
echo "  trust initialized (development=true, dev anchor added for 5 packages)"

NODE_RT_ID=$("$LCN_PACK" runtime-id --session-dir "$NODE")
NODE_PID=$(start_daemon "$NODE" "$WORK/node-run1")
echo "  packaged node started (pid=$NODE_PID, runtime=$NODE_RT_ID)"

wait_state "$NODE" package_manager ready 60 "$WORK/node-run1.err"
wait_state "$NODE" storage ready 60 "$WORK/node-run1.err"

for _ in $(seq 1 100); do
  nst=$(nctl --json call storage_module storage.status)
  nread=$(printf '%s' "$nst" | jq -r '.result.readiness // empty')
  npeers=$(printf '%s' "$nst" | jq -r '.result.peers // 0')
  if [ "$nread" = "ready" ] && [ "$npeers" -ge 1 ]; then
    break
  fi
  sleep 0.2
done
[ "$nread" = "ready" ] && [ "$npeers" -ge 1 ] ||
  die "node storage did not connect to loopback seeder (readiness=$nread, peers=$npeers)"
echo "  node storage ready & connected to loopback seeder (peers=$npeers)"

for _ in $(seq 1 50); do
  lsum=$(nctl --json module summary lez_rln)
  lfail=$(printf '%s' "$lsum" | jq -r '.result.failure // empty')
  [ "$lfail" = "prerequisite-unavailable" ] && break
  sleep 0.2
done
lstate=$(printf '%s' "$lsum" | jq -r '.result.state // empty')
lintent=$(printf '%s' "$lsum" | jq -r '.result.execution.intent // empty')
echo "  lez_rln pre-install: state=$lstate intent=$lintent failure=$lfail"
[ "$lstate" = "unloaded" ] || die "expected lez_rln state=unloaded, got $lstate"
[ "$lintent" = "requested" ] || die "expected lez_rln intent=requested (D7), got $lintent"
[ "$lfail" = "prerequisite-unavailable" ] || die "expected lez_rln failure=prerequisite-unavailable (D7), got $lfail"

# --- 4. Catalog fetch over lcn.storage_fetch, install, and D7 auto-recovery ---
step "4. Acquire catalog over lcn.storage_fetch, install packages, verify D7 auto-recovery"
cat_ok=0
for _ in $(seq 1 150); do
  cat_out=$(nctl --text catalog list 2>/dev/null || true)
  if printf '%s\n' "$cat_out" | grep -q "logos.lez_rln 0.5.0 (lgx)" &&
     printf '%s\n' "$cat_out" | grep -q "logos.rln 0.5.0 (lgx)" &&
     printf '%s\n' "$cat_out" | grep -q "logos.membership_alloc 0.5.0 (lgx)" &&
     printf '%s\n' "$cat_out" | grep -q "logos.delivery 0.5.0 (lgx)" &&
     printf '%s\n' "$cat_out" | grep -q "logos.lez_core 0.5.0 (lgx)"; then
    cat_ok=1
    break
  fi
  sleep 0.5
done
[ "$cat_ok" -eq 1 ] || {
  echo "--- node-run1.err tail ---" >&2
  tail -n 60 "$WORK/node-run1.err" >&2
  die "catalog v1 was not acquired over lcn.storage_fetch (last: $cat_out)"
}
echo "  catalog v1 acquired over lcn.storage_fetch:"
printf '%s\n' "$cat_out" | sed 's/^/    /'
grep -q "the configured catalog is in use: sequence 1, 5 entries" "$WORK/node-run1.err" ||
  die "expected configured catalog sequence 1 (5 entries) log line"

inst_err="$WORK/install-lez.err"
t0=$(now_ms) rc=0
inst_out=$(nctl --text package install logos.lez_rln 0.5.0 --progress 2>"$inst_err") || rc=$?
pkg_time "install logos.lez_rln 0.5.0 --progress" "$t0" "$rc"
[ "$rc" -eq 0 ] || die "package install logos.lez_rln 0.5.0 exited $rc: $inst_out $(cat "$inst_err")"
echo "  $inst_out"
grep -q "^progress: " "$inst_err" || die "expected progress lines during package install"
for pkg in logos.rln logos.membership_alloc logos.delivery logos.lez_core; do
  t0=$(now_ms) rc=0
  inst_out=$(nctl --text package install "$pkg" 0.5.0 2>&1) || rc=$?
  pkg_time "install $pkg 0.5.0" "$t0" "$rc"
  [ "$rc" -eq 0 ] || die "package install $pkg 0.5.0 exited $rc: $inst_out"
  printf '%s\n' "$inst_out" | sed 's/^/  /'
done

pkg_ls=$(nctl --text package list)
echo "  package list:"
printf '%s\n' "$pkg_ls" | sed 's/^/    /'
for want in "logos.delivery 0.5.0" "logos.lez_core 0.5.0" "logos.lez_rln 0.5.0" "logos.membership_alloc 0.5.0" "logos.rln 0.5.0"; do
  printf '%s\n' "$pkg_ls" | grep -qx "$want" || die "missing '$want' in package list"
done

wait_state "$NODE" lez_rln ready 60 "$WORK/node-run1.err"
echo "  configured package-backed lez_rln automatically recovered to ready!"

SUM1=$(nctl --json module summary lez_rln)
[ "$(printf '%s' "$SUM1" | jq -r '.result.selection.package.package')" = "logos.lez_rln" ] ||
  die "unexpected lez_rln summary package: $SUM1"
[ "$(printf '%s' "$SUM1" | jq -r '.result.selection.package.version')" = "0.5.0" ] ||
  die "unexpected lez_rln summary version: $SUM1"
[ "$(printf '%s' "$SUM1" | jq -r '.result.selection.signer.public_key')" = "$DEV_PUB" ] ||
  die "unexpected lez_rln summary signer: $SUM1"

WS1=$(nctl --json call lez_rln_module wallet_status --instance lez_rln)
[ "$(printf '%s' "$WS1" | jq -r .status)" = "ok" ] || die "lez_rln wallet_status failed: $WS1"
echo "  verified lez_rln summary (logos.lez_rln@0.5.0 + signer) & live wallet_status OK"

# --- 5. Runtime module create --package (D1 form (b) + Option 2 auto-grants) --
step "5. Runtime 'logosctl module create --package' (rln, membership_alloc, delivery, lez_core)"
RLN_CR=$(nctl --json module create rln_module --package logos.rln@0.5.0 --request-key n6b-rln-1)
[ "$(printf '%s' "$RLN_CR" | jq -r .status)" = "ok" ] || die "create rln_module failed: $RLN_CR"
RLN_INST=$(printf '%s' "$RLN_CR" | jq -r '.result.instance')
nctl module start rln_module --instance "$RLN_INST" >/dev/null
wait_state "$NODE" "$RLN_INST" ready 60 "$WORK/node-run1.err"
MEM1=$(nctl --json call rln_module get_memberships "registry_id=$RLN_REG" --instance "$RLN_INST")
[ "$(printf '%s' "$MEM1" | jq -r .status)" = "ok" ] || die "rln get_memberships failed: $MEM1"
echo "  dynamic rln_module ($RLN_INST) created, started & called via Option 2 auto-grants OK"

MAC_CR=$(nctl --json module create membership_allocation_client_module --package logos.membership_alloc@0.5.0 --request-key n6b-mac-1)
[ "$(printf '%s' "$MAC_CR" | jq -r .status)" = "ok" ] || die "create membership_allocation_client_module failed: $MAC_CR"
MAC_INST=$(printf '%s' "$MAC_CR" | jq -r '.result.instance')
nctl module start membership_allocation_client_module --instance "$MAC_INST" >/dev/null
wait_state "$NODE" "$MAC_INST" ready 60 "$WORK/node-run1.err"
MPEER=$(nctl --json call membership_allocation_client_module peer_id --instance "$MAC_INST" | jq -r '.result.peer_id // empty')
[ -n "$MPEER" ] || die "dynamic membership_alloc peer_id empty"
echo "  dynamic membership_allocation_client_module ($MAC_INST) created, started & called OK (peer=$MPEER)"

DEL_CR=$(nctl --json module create delivery_module --package logos.delivery@0.5.0 --request-key n6b-del-1)
[ "$(printf '%s' "$DEL_CR" | jq -r .status)" = "ok" ] || die "create delivery_module failed: $DEL_CR"
DEL_INST=$(printf '%s' "$DEL_CR" | jq -r '.result.instance')
nctl module start delivery_module --instance "$DEL_INST" >/dev/null
wait_state "$NODE" "$DEL_INST" ready 60 "$WORK/node-run1.err"
dstate=""
for _ in $(seq 1 100); do
  dstate=$(nctl --json call delivery_module node_state --instance "$DEL_INST" | jq -r '.result.state // empty')
  [ "$dstate" = "running" ] && break
  sleep 0.2
done
[ "$dstate" = "running" ] || die "dynamic delivery_module did not reach node_state=running (got '$dstate')"
DPEER=$(nctl --json call delivery_module node_info field=peer-id --instance "$DEL_INST" | jq -r '.result.value // empty')
[ -n "$DPEER" ] || die "dynamic delivery_module peer-id empty"
echo "  dynamic delivery_module ($DEL_INST) created, started & called via Option 2 auto-grants (peer=$DPEER)"

# [CW-C2] Zero-config packaged `lez_core`: exercises PM install + [SPEC LOADER §3] single-file
# stageArtifact() + dlopen of liblez_core + liblez_lp_bridge + libcore_ffi (`LC-F2`) with zero network calls!
LZC_CR=$(nctl --json module create lez_core --package logos.lez_core@0.5.0 --state lez_core_state --request-key n6b-lez-core-1)
[ "$(printf '%s' "$LZC_CR" | jq -r .status)" = "ok" ] || die "create lez_core failed: $LZC_CR"
LZC_INST=$(printf '%s' "$LZC_CR" | jq -r '.result.instance')
nctl module start lez_core --instance "$LZC_INST" >/dev/null
wait_state "$NODE" "$LZC_INST" ready 60 "$WORK/node-run1.err"
LZC_WS=$(nctl --json call lez_core wallet_status --instance "$LZC_INST")
[ "$(printf '%s' "$LZC_WS" | jq -r .status)" = "ok" ] || die "dynamic lez_core wallet_status failed: $LZC_WS"
echo "  dynamic lez_core ($LZC_INST) created, started & wallet_status OK (zero-config .lgx + LC-F2 dlopen)"

# --- 6. Restart persistence (item 18 / TF-44) --------------------------------
step "6. Restart persistence (item 18 / TF-44): clean stop, restart, fresh handoffs, pin replay"
printf 'n6b-persisted-v050' >"$NODE/state/modules/lez_rln/canary.txt"

stop_daemon "packaged-node" "$NODE" "$NODE_PID"
NODE_PID=0
echo "  stopped packaged node cleanly (0 Module Hosts left)"

NODE_PID=$(start_daemon "$NODE" "$WORK/node-run2")
wait_state "$NODE" package_manager ready 60 "$WORK/node-run2.err"
wait_state "$NODE" storage ready 60 "$WORK/node-run2.err"
wait_state "$NODE" lez_rln ready 60 "$WORK/node-run2.err"

grep -q "the kept catalog is in use" "$WORK/node-run2.err" ||
  die "expected PM to use kept catalog across restart"
[ "$(cat "$NODE/state/modules/lez_rln/canary.txt")" = "n6b-persisted-v050" ] ||
  die "lez_rln state canary lost across restart"
WS2=$(nctl --json call lez_rln_module wallet_status --instance lez_rln)
[ "$(printf '%s' "$WS2" | jq -r .status)" = "ok" ] || die "lez_rln wallet_status after restart failed: $WS2"

wait_state "$NODE" "$RLN_INST" ready 60 "$WORK/node-run2.err"
MEM2=$(nctl --json call rln_module get_memberships "registry_id=$RLN_REG" --instance "$RLN_INST")
[ "$(printf '%s' "$MEM2" | jq -r .status)" = "ok" ] || die "rln get_memberships after restart failed: $MEM2"

RLN_PROBE=$(nctl --json module create rln_module | jq -r '.result.instance // empty')
[ -n "$RLN_PROBE" ] && [ "$RLN_PROBE" != "$RLN_INST" ] ||
  die "expected pin replay create without --package to succeed"
nctl module retire "$RLN_PROBE" >/dev/null
echo "  restart persistence verified (kept catalog, fresh handoffs, state preserved, pin replay OK)"

# --- 7. Live update (0.5.1), RUN-0997, retire + remove, replacement + state_transfers ---
step "7. Live package update (0.5.1 via catalog-from), RUN-0997, remove, replacement + state_transfers"
read -r LEZ051_CID LEZ051_LOC < <(upload_to_seeder "$PKG_DIR/logos.lez_rln-0.5.1.lgx")
echo "  uploaded logos.lez_rln@0.5.1 cid=$LEZ051_CID"

CAT2_OUT=$("$LCN_PKG" catalog-from \
  --storage:main \
  --sequence:2 \
  --entry:"$PKG_DIR/logos.lez_rln-0.5.0.lgx=$LEZ050_LOC" \
  --entry:"$PKG_DIR/logos.lez_rln-0.5.1.lgx=$LEZ051_LOC" \
  --entry:"$PKG_DIR/logos.rln-0.5.0.lgx=$RLN050_LOC" \
  --entry:"$PKG_DIR/logos.membership_alloc-0.5.0.lgx=$MAC050_LOC" \
  --entry:"$PKG_DIR/logos.delivery-0.5.0.lgx=$DEL050_LOC" \
  --entry:"$PKG_DIR/logos.lez_core-0.5.0.lgx=$LZC050_LOC" \
  --out:"$PKG_DIR/catalog-v2.cbor")
CAT2_DIGEST=$(printf '%s\n' "$CAT2_OUT" | sed -n 's/^digest: //p')
[ "${#CAT2_DIGEST}" -eq 64 ] || die "unexpected catalog-from v2 output: $CAT2_OUT"
read -r CAT2_CID CAT2_LOC < <(upload_to_seeder "$PKG_DIR/catalog-v2.cbor")
echo "  uploaded catalog v2 via catalog-from (seq=2, cid=$CAT2_CID, digest=${CAT2_DIGEST:0:16}...)"

stop_daemon "packaged-node" "$NODE" "$NODE_PID"
NODE_PID=0

"$LCN_PACK" node-config \
  --runtime-id "$NODE_RT_ID" \
  --bootstrap-spr "$SEEDER_SPR" \
  --catalog-locator "$CAT2_LOC" \
  --catalog-digest "$CAT2_DIGEST" \
  --lez-version 0.5.0 \
  --allow-runtime-pins \
  --out "$WORK/node-v2-cat.cbor" >/dev/null
nctl daemon config set "@$WORK/node-v2-cat.cbor" >/dev/null

NODE_PID=$(start_daemon "$NODE" "$WORK/node-run3")
wait_state "$NODE" package_manager ready 60 "$WORK/node-run3.err"
wait_state "$NODE" storage ready 60 "$WORK/node-run3.err"
wait_state "$NODE" lez_rln ready 60 "$WORK/node-run3.err"

cat2_ok=0
for _ in $(seq 1 150); do
  cat2_out=$(nctl --text catalog list logos.lez_rln 2>/dev/null || true)
  if printf '%s\n' "$cat2_out" | grep -q "logos.lez_rln 0.5.1 (lgx)"; then
    cat2_ok=1
    break
  fi
  sleep 0.5
done
[ "$cat2_ok" -eq 1 ] || die "catalog v2 did not advertise logos.lez_rln 0.5.1 (last: $cat2_out)"
echo "  catalog v2 active:"
printf '%s\n' "$cat2_out" | sed 's/^/    /'

# [G1038 / logosd v0.7.0] Guard: package update refuses to remove a held version unless
# --even-if-held is passed; then verify RUN-0997 with --even-if-held.
rc_held=0
nctl --text package update logos.lez_rln 0.5.0 --to 0.5.1 2>"$WORK/upd-held.err" || rc_held=$?
[ "$rc_held" -ne 0 ] && grep -q "held: logos.lez_rln 0.5.0" "$WORK/upd-held.err" ||
  die "expected held-package refusal for logos.lez_rln 0.5.0 (rc=$rc_held): $(cat "$WORK/upd-held.err")"
echo "  held-package guard verified: refused update of held logos.lez_rln 0.5.0 without --even-if-held"

t0=$(now_ms) rc=0
upd_out=$(nctl --text package update logos.lez_rln 0.5.0 --to 0.5.1 --even-if-held --progress 2>"$WORK/upd.err") || rc=$?
pkg_time "update logos.lez_rln 0.5.0 --to 0.5.1 --progress" "$t0" "$rc"
[ "$rc" -eq 0 ] || die "package update logos.lez_rln exited $rc: $upd_out $(cat "$WORK/upd.err")"
echo "  $upd_out"
grep -q "^progress: " "$WORK/upd.err" || die "expected progress lines during package update"

# RUN-0997: existing running lez_rln (0.5.0) instance MUST stay untouched!
[ "$(module_rec "$NODE" lez_rln | jq -r .state)" = "ready" ] || die "RUN-0997 violated: lez_rln no longer ready"
SUM_PRE=$(nctl --json module summary lez_rln)
[ "$(printf '%s' "$SUM_PRE" | jq -r '.result.selection.package.version')" = "0.5.0" ] ||
  die "RUN-0997 violated: lez_rln version changed while running: $SUM_PRE"
WS_PRE=$(nctl --json call lez_rln_module wallet_status --instance lez_rln)
[ "$(printf '%s' "$WS_PRE" | jq -r .status)" = "ok" ] || die "RUN-0997 violated: lez_rln call failed"
echo "  RUN-0997 verified: running lez_rln (0.5.0) untouched after package update to 0.5.1"

# Stop & retire dynamic runtime instances (no revocation on retirement: G728) + package remove!
nctl module stop rln_module --instance "$RLN_INST" >/dev/null
wait_state "$NODE" "$RLN_INST" unloaded 60 "$WORK/node-run3.err"
nctl module retire "$RLN_INST" >/dev/null
nctl module stop membership_allocation_client_module --instance "$MAC_INST" >/dev/null
wait_state "$NODE" "$MAC_INST" unloaded 60 "$WORK/node-run3.err"
nctl module retire "$MAC_INST" >/dev/null
nctl module stop delivery_module --instance "$DEL_INST" >/dev/null
wait_state "$NODE" "$DEL_INST" unloaded 60 "$WORK/node-run3.err"
nctl module retire "$DEL_INST" >/dev/null
nctl module stop lez_core --instance "$LZC_INST" >/dev/null
wait_state "$NODE" "$LZC_INST" unloaded 60 "$WORK/node-run3.err"
nctl module retire "$LZC_INST" >/dev/null

# Clear runtime package pins for the retired instances (G979 / G1038) before package remove.
nctl clear-package-pin rln_module >/dev/null
nctl clear-package-pin membership_allocation_client_module >/dev/null
nctl clear-package-pin delivery_module >/dev/null
nctl clear-package-pin lez_core >/dev/null

nctl --text package remove logos.rln 0.5.0 --progress 2>"$WORK/rm.err" | sed 's/^/  /'
grep -q "progress: removing" "$WORK/rm.err" || die "expected progress: removing"
nctl --text package remove logos.membership_alloc 0.5.0 | sed 's/^/  /'
nctl --text package remove logos.delivery 0.5.0 | sed 's/^/  /'
nctl --text package remove logos.lez_core 0.5.0 | sed 's/^/  /'
# No revocation on retirement (G728): the daemon keeps a retired instance's Option 2
# auto-grants and logs no revocation. The daemon logs its "package auto-grant:" lines
# at info, which these logs carry, as run 1's issuing lines show.
for inst in "$RLN_INST" "$MAC_INST" "$DEL_INST" "$LZC_INST"; do
  grep -q "package auto-grant: issued publish-event grant .* to $inst\$" "$WORK/node-run1.err" ||
    die "expected run 1's auto-grant issue line for $inst"
done
if grep "package auto-grant: revoked grant" "$WORK/node-run3.err"; then
  die "a retirement revoked an Option 2 auto-grant (G728: no revocation on retirement)"
fi
echo "  retire with no revocation on retirement verified for $RLN_INST, $MAC_INST, $DEL_INST, and $LZC_INST"
pkg_after=$(nctl --json package list | jq -r '.result.packages[] | "\(.identity.package) \(.identity.version)"')
[ "$pkg_after" = "logos.lez_rln 0.5.1" ] || die "unexpected package list after update+remove: '$pkg_after'"
echo "  package list after update & remove: $pkg_after"

# Upgrade via replacement instance lez_rln_v2 (0.5.1) + state_transfers (move lez_rln -> lez_rln_v2)!
stop_daemon "packaged-node" "$NODE" "$NODE_PID"
NODE_PID=0

"$LCN_PACK" node-config \
  --runtime-id "$NODE_RT_ID" \
  --bootstrap-spr "$SEEDER_SPR" \
  --catalog-locator "$CAT2_LOC" \
  --catalog-digest "$CAT2_DIGEST" \
  --allow-runtime-pins \
  --lez-instance lez_rln_v2 \
  --lez-version 0.5.1 \
  --lez-state lez_rln_v2 \
  --transfer-from lez_rln \
  --out "$WORK/node-v2-upgrade.cbor" >/dev/null
nctl daemon config set "@$WORK/node-v2-upgrade.cbor" >/dev/null

NODE_PID=$(start_daemon "$NODE" "$WORK/node-run4")
wait_state "$NODE" package_manager ready 60 "$WORK/node-run4.err"
wait_state "$NODE" storage ready 60 "$WORK/node-run4.err"
wait_state "$NODE" lez_rln_v2 ready 60 "$WORK/node-run4.err"

SUM2=$(nctl --json module summary lez_rln_v2)
[ "$(printf '%s' "$SUM2" | jq -r '.result.selection.package.version')" = "0.5.1" ] ||
  die "expected lez_rln_v2 version=0.5.1: $SUM2"
[ "$(printf '%s' "$SUM2" | jq -r '.result.selection.signer.public_key')" = "$DEV_PUB" ] ||
  die "expected lez_rln_v2 signer=$DEV_PUB: $SUM2"
[ -f "$NODE/state/modules/lez_rln_v2/canary.txt" ] ||
  die "state_transfers did not move canary.txt into lez_rln_v2"
[ "$(cat "$NODE/state/modules/lez_rln_v2/canary.txt")" = "n6b-persisted-v050" ] ||
  die "canary.txt contents corrupted during state_transfers"
WS3=$(nctl --json call lez_rln_module wallet_status --instance lez_rln_v2)
[ "$(printf '%s' "$WS3" | jq -r .status)" = "ok" ] || die "lez_rln_v2 wallet_status failed: $WS3"
echo "  replacement lez_rln_v2 (0.5.1) + state_transfers verified (canary moved, wallet_status OK)"

stop_daemon "packaged-node" "$NODE" "$NODE_PID"
NODE_PID=0

# --- 8. Release-flavour check (item 19: development switch OFF refuses dev key) ---
step "8. Release-flavour check (development switch OFF refuses dev-signed anchor/package)"
"$LCN_PACK" node-config \
  --bootstrap-spr "$SEEDER_SPR" \
  --catalog-locator "$CAT1_LOC" \
  --catalog-digest "$CAT1_DIGEST" \
  --no-lez \
  --out "$WORK/rel-config.cbor" >/dev/null

rctl init --config "@$WORK/rel-config.cbor" >/dev/null
rctl trust anchor add --kid dev --key "$DEV_PUB" --development \
  logos.lez_rln logos.rln logos.membership_alloc logos.delivery >/dev/null

REL_TRUST=$(rctl --json trust show)
[ "$(printf '%s' "$REL_TRUST" | jq -r '.result.development')" = "false" ] ||
  die "expected release session development=false: $REL_TRUST"

REL_PID=$(start_daemon "$REL" "$WORK/rel-run")
wait_state "$REL" package_manager ready 60 "$WORK/rel-run.err"
wait_state "$REL" storage ready 60 "$WORK/rel-run.err"

rel_cat_ok=0
for _ in $(seq 1 150); do
  rel_cat=$(rctl --text catalog list 2>/dev/null || true)
  if printf '%s\n' "$rel_cat" | grep -q "logos.lez_rln 0.5.0 (lgx)"; then
    rel_cat_ok=1
    break
  fi
  sleep 0.5
done
[ "$rel_cat_ok" -eq 1 ] || die "release node did not acquire catalog v1"

rel_rc=0 t0=$(now_ms)
rel_err=$(rctl --text package install logos.lez_rln 0.5.0 2>&1) || rel_rc=$?
pkg_time "install logos.lez_rln 0.5.0 (release node, refused)" "$t0" "$rel_rc"
echo "  release install refusal (exit=$rel_rc): $rel_err"
[ "$rel_rc" -eq 5 ] || die "expected release install exit 5, got $rel_rc ($rel_err)"
printf '%s' "$rel_err" | grep -q "signature-verification-failed" ||
  die "expected signature-verification-failed on release session, got: $rel_err"

rel_pkgs=$(rctl --text package list)
[ "$rel_pkgs" = "no packages installed" ] || die "expected empty package list on release session, got: $rel_pkgs"
echo "  release-flavour check verified: dev-signed package cleanly refused with development switch OFF"

stop_daemon "release-node" "$REL" "$REL_PID"
REL_PID=0
stop_daemon "seeder" "$SEEDER" "$SEEDER_PID"
SEEDER_PID=0

echo ""
echo "E2E_PACKAGED_NODE_ALL_OK (total $((SECONDS - T0))s)"
