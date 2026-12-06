# Body of `nix run .#build-ios-demo` (nix/demo-ios.nix injects kit, demoTools, logosdPkg,
# logosctlBin, moduleHost, storagePkg, deliveryPkg, rlnPkg, openmetricsPkg, fetchCddl,
# metricsCddl, buildRuntime, buildStorage, buildDelivery, buildRln, buildOpenmetrics, refuse).
#
# Needs Xcode with an iOS Simulator runtime (run outside Nix sandbox; unset DEVELOPER_DIR,
# SDKROOT, MACOSX_DEPLOYMENT_TARGET, IPHONEOS_DEPLOYMENT_TARGET).
#
# Usage: build-ios-demo [DIR]
#   Writes DIR/transcript.txt, DIR/frameworks/, DIR/app/DemoApp.app, DIR/logs/.
#   Exits 0 only when all §5 checks (steps 1-8, 6a-A, 6a-B/[F3], 6b 10x clean shutdown,
#   6c 10x kill-9 [F2]) and G106 isolation (iphonesimulator + iphoneos) pass and
#   DIR/transcript.txt ends with `DEMO_IOS_OK`.
#
# Optional env:
#   DEMO_IOS_FW_CACHE=/path/to/dir   reuse or populate pre-built upstream iOS frameworks
#                                    (default: unset -> builds all 5 from scratch).

out=${1:-build/demo-ios}
mkdir -p "$out"
out=$(cd "$out" && pwd)

minIos=15.0
simTarget="arm64-apple-ios${minIos}-simulator"
devTarget="arm64-apple-ios${minIos}"
bundleId="co.logos.m27demo"

# Use only Xcode's toolchain (never Nix SDK/DEVELOPER_DIR).
unset DEVELOPER_DIR SDKROOT MACOSX_DEPLOYMENT_TARGET IPHONEOS_DEPLOYMENT_TARGET
xcrun=/usr/bin/xcrun
codesign=/usr/bin/codesign
if ! simSdk=$("$xcrun" --sdk iphonesimulator --show-sdk-path 2>/dev/null) ||
  ! devSdk=$("$xcrun" --sdk iphoneos --show-sdk-path 2>/dev/null) ||
  ! clang=$("$xcrun" --sdk iphonesimulator -f clang 2>/dev/null) ||
  ! swiftc=$("$xcrun" --sdk iphonesimulator -f swiftc 2>/dev/null); then
  echo "build-ios-demo: no iOS SDK; install Xcode and select it with xcode-select" >&2
  exit 1
fi
toolchain=$(dirname "$clang")
export PATH="$toolchain:$PATH"
export CC="$toolchain/clang" CXX="$toolchain/clang++"
nm_() { "$xcrun" nm "$@"; }
otool_() { "$xcrun" otool "$@"; }
strip_() { "$xcrun" strip "$@"; }

work=$(mktemp -d "${TMPDIR:-/tmp}/lcn-m27-demo-ios-XXXXXX")

cleanup() {
  local f pid udid peerDir logDir
  for f in "$work"/bg_pids "$work"/stream_pid; do
    if [ -s "$f" ]; then
      while read -r pid; do
        [ -n "$pid" ] && kill "$pid" >/dev/null 2>&1 || true
      done <"$f"
    fi
  done
  mkdir -p "$out/logs"
  if [ -s "$work/log_dir" ]; then
    logDir=$(cat "$work/log_dir")
    if [ -n "$logDir" ] && [ -d "$logDir" ]; then
      cp "$logDir/demo.log" "$out/logs/demo.log" 2>/dev/null || true
      cp "$logDir/runtime-stderr.log" "$out/logs/runtime-stderr.log" 2>/dev/null || true
    fi
  fi
  if [ -s "$work/peer_dir" ]; then
    peerDir=$(cat "$work/peer_dir")
    if [ -n "$peerDir" ] && [ -d "$peerDir" ]; then
      cp -R "$peerDir/logs" "$out/logs/peer-logs" 2>/dev/null || true
      "$logosctlBin" --session-dir "$peerDir" --json --timeout 30000 daemon stop --wait >/dev/null 2>&1 || true
    fi
  fi
  if [ -s "$work/udid" ]; then
    udid=$(cat "$work/udid")
    if [ -n "$udid" ]; then
      "$xcrun" simctl shutdown "$udid" >/dev/null 2>&1 || true
      "$xcrun" simctl delete "$udid" >/dev/null 2>&1 || true
    fi
  fi
  rm -rf "$work"
}
trap cleanup EXIT

hex() { printf '%s' "$1" | od -An -tx1 | tr -d ' \n'; }

build_or_cache_fw() {
  local name=$1 builder=$2 checkRel=$3 dst="$out/frameworks/$1"
  local cacheDir="${DEMO_IOS_FW_CACHE:-}"
  if [ -n "$cacheDir" ] && [ -e "$cacheDir/$name/$checkRel" ]; then
    echo "-- $name: reusing cached iOS build from $cacheDir/$name"
    rm -rf "$dst"
    mkdir -p "$out/frameworks"
    cp -R "$cacheDir/$name" "$dst"
    return 0
  fi
  echo "-- $name: building with $builder"
  if [ -n "$cacheDir" ]; then
    mkdir -p "$cacheDir/$name"
    "$builder" "$cacheDir/$name"
    rm -rf "$dst"
    mkdir -p "$out/frameworks"
    cp -R "$cacheDir/$name" "$dst"
  else
    mkdir -p "$dst"
    "$builder" "$dst"
  fi
}

build_demo_fw() {
  local sdk=$1 sdkPath=$2 target=$3 auditPlatform=$4 plistPlatform=$5
  local fwDir="$out/frameworks/demo/$sdk/LogosDemoModule.framework"
  local bin="$fwDir/LogosDemoModule"
  echo "-- LogosDemoModule.framework for $sdk ($target)"
  rm -rf "$fwDir"
  mkdir -p "$fwDir"
  (
    cd "$work/demo-src"
    nim c --hints:off --mm:orc -d:release --noNimblePath "${demoPaths[@]}" \
      -d:noSignalHandler --import:logos_sdk_common/base/hostsignals \
      -d:demoStorageCddl="$storagePkg/storage_module.cddl" \
      -d:demoDeliveryCddl="$deliveryPkg/delivery_module.cddl" \
      -d:demoRlnCddl="$rlnPkg/rln_module.cddl" \
      -d:demoOpenmetricsCddl="$openmetricsPkg/openmetrics_module.cddl" \
      -d:demoFetchCddl="$fetchCddl" \
      -d:demoMetricsCddl="$metricsCddl" \
      --os:ios --cpu:arm64 --cc:clang \
      --nimcache:"$work/nc-demo-$sdk" \
      --passC:"-target $target -isysroot $sdkPath" \
      --passL:"-target $target -isysroot $sdkPath" \
      --passL:-Wl,-install_name,@rpath/LogosDemoModule.framework/LogosDemoModule \
      --passL:-Wl,-exported_symbols_list,link/link.exports \
      --app:lib --nimMainPrefix:liblogos_demo_module \
      -o:"$bin" demo_module.nim </dev/null
  )
  strip_ -x "$bin"
  cat >"$fwDir/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>LogosDemoModule</string>
  <key>CFBundleIdentifier</key><string>co.logos.LogosDemoModule</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>LogosDemoModule</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>MinimumOSVersion</key><string>${minIos}</string>
  <key>CFBundleSupportedPlatforms</key>
  <array><string>${plistPlatform}</string></array>
</dict>
</plist>
EOF
  mobile-audit --platform "$auditPlatform" "${refuse[@]}" \
    --exports "$work/demo-src/link/link.exports" \
    --allow-needed /System/Library/Frameworks/Security.framework/Security \
    "$bin"
}

check_isolation_slice() {
  local slice=$1 fwSub=$2 rustSub=$3 omSub=$4
  echo "== G106 isolation ($slice): exports, cross-library undefined symbols, NEEDED libs"
  local isoDir="$out/isolation/$slice"
  mkdir -p "$isoDir"
  local -A libof=(
    [runtime]="$out/frameworks/runtime/$fwSub/LogosRuntime.framework/LogosRuntime"
    [demo_module]="$out/frameworks/demo/$fwSub/LogosDemoModule.framework/LogosDemoModule"
    [storage_module]="$out/frameworks/storage/$fwSub/LogosStorageModule.framework/LogosStorageModule"
    [delivery_module]="$out/frameworks/delivery/$fwSub/LogosDeliveryModule.framework/LogosDeliveryModule"
    [rln_module]="$out/frameworks/rln/$rustSub/liblogos_rln_module.dylib"
    [openmetrics_module]="$out/frameworks/openmetrics/$omSub/logos_openmetrics_module.framework/logos_openmetrics_module"
  )
  local -A listof=(
    [runtime]="$kit/lists/runtime.exports"
    [demo_module]="$kit/lists/demo_module_link.exports"
    [storage_module]="$kit/lists/storage_module.exports"
    [delivery_module]="$kit/lists/delivery_module.exports"
    [rln_module]="$kit/lists/rln_module.exports"
    [openmetrics_module]="$kit/lists/openmetrics_module.exp"
  )
  local names=(runtime demo_module storage_module delivery_module rln_module openmetrics_module)
  local m l list others clash needed badNeeded ssl ok=1
  for m in "${names[@]}"; do
    l="${libof[$m]}"
    if [ ! -f "$l" ]; then
      echo "FAIL: missing library $l"
      return 1
    fi
    nm_ -gU "$l" | awk '{print $3}' | sort -u >"$isoDir/exports-$m"
    nm_ -u "$l" | sort -u >"$isoDir/undefined-$m"
  done
  for m in "${names[@]}"; do
    l="${libof[$m]}"
    list=$(grep -E '^_[A-Za-z0-9_]+$' "${listof[$m]}" | sort -u)
    echo "-- [$slice] $m ($l)"
    echo "   exports ($(wc -l <"$isoDir/exports-$m" | tr -d ' ')): $(tr '\n' ' ' <"$isoDir/exports-$m" | cut -c1-600)"
    if [ "$(cat "$isoDir/exports-$m")" = "$list" ]; then
      echo "   exports == linker list ($(printf '%s\n' "$list" | wc -l | tr -d ' ') names): YES"
    else
      echo "   exports == linker list: NO"
      diff <(printf '%s\n' "$list") "$isoDir/exports-$m" | sed 's/^/     /' | head -n 30 || true
      ok=0
    fi
    needed=$(otool_ -L "$l" | tail -n +3 | awk '{print $1}')
    echo "   NEEDED: $(printf '%s\n' "$needed" | tr '\n' ' ')"
    badNeeded=$(printf '%s\n' "$needed" | grep -vE '^(/usr/lib/|/System/Library/Frameworks/|$)' || true)
    if [ -n "$badNeeded" ]; then
      echo "   FAIL non-platform NEEDED: $badNeeded"
      ok=0
    fi
    others=$(for o in "${names[@]}"; do [ "$o" = "$m" ] || cat "$isoDir/exports-$o"; done | sort -u)
    clash=$(comm -12 "$isoDir/undefined-$m" <(printf '%s\n' "$others") | tr '\n' ' ')
    echo "   undefined: $(wc -l <"$isoDir/undefined-$m" | tr -d ' '); cross-library clashes: ${clash:-none}"
    [ -z "$clash" ] || ok=0
    ssl=$(nm_ "$l" 2>/dev/null | grep -cE ' [tT] _?SSL_do_handshake$' || true)
    echo "   BoringSSL (local SSL_do_handshake): $([ "$ssl" -gt 0 ] && echo carried || echo none)"
  done
  if [ "$ok" = 1 ]; then
    echo "ISOLATION_${slice^^}_OK"
    return 0
  else
    echo "ISOLATION_${slice^^}_FAILED"
    return 1
  fi
}

# Host peer logosd management
PEER_DIR=""
PEER_DELIVERY_ADDR=""
PEER_STORAGE_ID=""
PEER_STORAGE_ADDR=""
PEER_STORAGE_SPR=""
SEED_CID=""

peer_ctl() { "$logosctlBin" --session-dir "$PEER_DIR" --json --timeout 120000 "$@"; }

peer_ctl_ok() {
  local filter=$1 what=$2 res
  shift 2
  res=$(peer_ctl "$@" 2>&1)
  if [ "$(printf '%s' "$res" | jq -r '.status // empty' 2>/dev/null)" = ok ]; then
    printf '%s\n' "$res" | jq -c "$filter"
  else
    echo "peer $what failed: $res"
    return 1
  fi
}

stop_host_peer() {
  if [ -s "$work/stream_pid" ]; then
    local spid
    spid=$(cat "$work/stream_pid")
    [ -n "$spid" ] && kill "$spid" >/dev/null 2>&1 || true
    : >"$work/stream_pid"
  fi
  if [ -n "$PEER_DIR" ] && [ -d "$PEER_DIR" ]; then
    peer_ctl daemon stop --wait >/dev/null 2>&1 || true
  fi
}

start_host_peer() {
  local dir=$1 seedFile=${2:-}
  stop_host_peer
  rm -rf "$dir"
  mkdir -p "$dir/files"
  PEER_DIR="$dir/session"
  echo "$PEER_DIR" >"$work/peer_dir"

  "$demoTools/bin/demo-peer-config" \
    --out "$dir/peer.cbor" \
    --delivery-pkg "$deliveryPkg" \
    --storage-pkg "$storagePkg" \
    --module-host "$moduleHost" \
    --fetch-cddl "$fetchCddl" \
    --metrics-cddl "$metricsCddl" \
    --import-root "$dir/files" \
    --listen-ip 127.0.0.1 \
    --storage-extip 127.0.0.1

  peer_ctl_ok '{status, development: .result.development}' "init" \
    init --development --config "@$dir/peer.cbor"
  peer_ctl_ok '{status, pid: .result.pid}' "daemon start" \
    daemon start --wait-ready --log-level info
  peer_ctl_ok '{status, state: .result.state}' "module wait delivery_module" \
    module wait delivery_module --state ready

  local state=""
  for _ in $(seq 120); do
    state=$(peer_ctl call delivery_module node_state | jq -r '.result.state // empty')
    [ "$state" = running ] && break
    sleep 0.5
  done
  echo "host peer delivery node_state: $state"
  [ "$state" = running ] || { echo "FAIL: host delivery did not reach running"; return 1; }

  local maddrs peerId quic
  maddrs=$(peer_ctl call delivery_module node_info field=multiaddrs | jq -r '.result.value')
  peerId=$(peer_ctl call delivery_module node_info field=peer-id | jq -r '.result.value')
  quic=$(printf '%s\n' "$maddrs" | grep -oE '/ip4/127\.0\.0\.1/udp/[0-9]+/quic-v1' | head -1)
  [ -n "$quic" ] && [ -n "$peerId" ] || { echo "FAIL: host delivery missing QUIC addr ($maddrs)"; return 1; }
  PEER_DELIVERY_ADDR="$quic/p2p/$peerId"
  echo "host peer delivery static node: $PEER_DELIVERY_ADDR"

  peer_ctl_ok '{status, state: .result.state}' "module wait storage_module" \
    module wait storage_module --state ready
  local snode=""
  for _ in $(seq 240); do
    snode=$(peer_ctl call storage_module status | jq -r '.result.node // empty')
    [ "$snode" = running ] && break
    sleep 0.5
  done
  [ "$snode" = running ] || { echo "FAIL: host storage did not reach running"; return 1; }

  local debug
  debug=$(peer_ctl call storage_module debug)
  PEER_STORAGE_ID=$(printf '%s' "$debug" | jq -r '.result.peer_id // empty')
  PEER_STORAGE_ADDR=$(printf '%s' "$debug" | jq -r '.result.addrs[]?' | grep -E '^/ip4/127\.0\.0\.1/tcp/[0-9]+$' | head -1)
  PEER_STORAGE_SPR=$(printf '%s' "$debug" | jq -r '.result.spr // empty')
  echo "host peer storage: peer_id=$PEER_STORAGE_ID addr=$PEER_STORAGE_ADDR"
  [ -n "$PEER_STORAGE_ID" ] && [ -n "$PEER_STORAGE_ADDR" ] && [ -n "$PEER_STORAGE_SPR" ] || {
    echo "FAIL: host storage missing debug info: $debug"
    return 1
  }

  SEED_CID=""
  if [ -n "$seedFile" ]; then
    cp "$seedFile" "$dir/files/seed.bin"
    local up
    up=$(peer_ctl call storage_module upload_file "path=$dir/files/seed.bin")
    SEED_CID=$(printf '%s' "$up" | jq -r '.result.cid // empty')
    [ -n "$SEED_CID" ] || { echo "FAIL: host storage upload_file failed: $up"; return 1; }
    echo "host peer uploaded seed file ($(wc -c <"$dir/files/seed.bin" | tr -d ' ') bytes) as cid=$SEED_CID"
  fi

  peer_ctl call delivery_module subscribe content_topic=/lcn/m27/a2b/proto | jq -c .
  "$logosctlBin" --session-dir "$PEER_DIR" --json subscribe delivery_module message_received --for 900s \
    >"$dir/peer-events.jsonl" 2>"$dir/peer-events.err" &
  echo $! >"$work/stream_pid"
}

# Simulator app control helpers
UDID=""
DATA_DIR=""
CTL_DIR=""
LOG_DIR=""
APP_BUNDLE=""
APP_PID=""
CMD_SEQ=1

codesign_bundle() {
  local bundle=$1 fw
  for fw in "$bundle"/Frameworks/*.framework "$bundle"/Frameworks/*.dylib; do
    [ -e "$fw" ] || continue
    "$codesign" --force --sign - "$fw" >/dev/null 2>&1
  done
  "$codesign" --force --sign - "$bundle" >/dev/null 2>&1
}

install_bundle_config() {
  local delivAddr=$1 storageSpr=$2 installedApp
  installedApp=$("$xcrun" simctl get_app_container "$UDID" "$bundleId" app)
  chmod u+w "$APP_BUNDLE/app-config.cbor" 2>/dev/null || true
  "$demoTools/bin/demo-config" \
    --out "$APP_BUNDLE/app-config.cbor" \
    --base "$DATA_DIR/Library/Application Support/lcn" \
    --delivery-peer "$delivAddr" \
    --storage-bootstrap "$storageSpr" \
    --storage-pkg "$storagePkg" \
    --delivery-pkg "$deliveryPkg" \
    --rln-pkg "$rlnPkg" \
    --openmetrics-pkg "$openmetricsPkg" \
    --fetch-cddl "$fetchCddl" \
    --metrics-cddl "$metricsCddl" \
    --listen-ip 127.0.0.1 \
    --storage-extip 127.0.0.1 \
    --storage-store-kind sqlite \
    --openmetrics-port 0
  chmod 0444 "$APP_BUNDLE/app-config.cbor"
  codesign_bundle "$APP_BUNDLE"

  # Place read-only app-config.cbor inside the installed Bundle.main container and re-sign
  # so the allocated data container UUID stays fixed across config updates.
  chmod u+w "$installedApp/app-config.cbor" 2>/dev/null || true
  cp -f "$APP_BUNDLE/app-config.cbor" "$installedApp/app-config.cbor"
  chmod 0444 "$installedApp/app-config.cbor"
  codesign_bundle "$installedApp"
  "$codesign" --verify --deep --strict "$installedApp"

  local checkDir
  checkDir=$("$xcrun" simctl get_app_container "$UDID" "$bundleId" data)
  if [ "$checkDir" != "$DATA_DIR" ]; then
    echo "FAIL: app data container changed ($DATA_DIR -> $checkDir)"
    return 1
  fi
  if [ -e "$DATA_DIR/app-config.cbor" ] || [ -e "$DATA_DIR/Library/Application Support/lcn/app-config.cbor" ]; then
    echo "FAIL: writable app-config.cbor found in data container!"
    return 1
  fi
  echo "installed signed DemoApp.app with read-only Bundle.main/app-config.cbor (mode 0444, container=$DATA_DIR)"
}

launch_app() {
  mkdir -p "$CTL_DIR" "$LOG_DIR"
  rm -f "$CTL_DIR"/cmd.* "$CTL_DIR"/res.* "$CTL_DIR"/started.*
  local outLine pid=""
  outLine=$("$xcrun" simctl launch "$UDID" "$bundleId")
  pid=$(printf '%s\n' "$outLine" | awk -F': ' '{print $2}' | tr -d '[:space:]')
  if [ -z "$pid" ]; then
    echo "FAIL: simctl launch did not return PID ($outLine)"
    return 1
  fi
  APP_PID="$pid"
  CMD_SEQ=1
  local t0=$SECONDS startedFile="$CTL_DIR/started.$APP_PID"
  while [ $((SECONDS - t0)) -lt 120 ]; do
    if [ -f "$startedFile" ]; then
      local line
      line=$(cat "$startedFile")
      echo "DemoApp launched (pid=$APP_PID, $((SECONDS - t0)) s): $line"
      case "$line" in
        "OK "*) return 0 ;;
        *) echo "FAIL: DemoApp startup failed: $line"; return 1 ;;
      esac
    fi
    if ! kill -0 "$APP_PID" 2>/dev/null; then
      echo "FAIL: DemoApp (pid=$APP_PID) died before reporting started"
      [ -f "$LOG_DIR/demo.log" ] && tail -n 40 "$LOG_DIR/demo.log"
      [ -f "$LOG_DIR/runtime-stderr.log" ] && tail -n 40 "$LOG_DIR/runtime-stderr.log"
      return 1
    fi
    sleep 0.2
  done
  echo "FAIL: DemoApp (pid=$APP_PID) did not report started within 120 s"
  return 1
}

LAST_RES=""
send_cmd() {
  local cmd=$1 timeoutSec=${2:-360}
  local seq=$CMD_SEQ
  CMD_SEQ=$((CMD_SEQ + 1))
  local cmdFile="$CTL_DIR/cmd.$APP_PID.$seq"
  local resFile="$CTL_DIR/res.$APP_PID.$seq"
  printf '%s\n' "$cmd" >"$cmdFile.tmp"
  mv "$cmdFile.tmp" "$cmdFile"
  local t0=$SECONDS
  while [ $((SECONDS - t0)) -lt "$timeoutSec" ]; do
    if [ -f "$resFile" ]; then
      LAST_RES=$(cat "$resFile")
      echo "  [cmd $seq] $cmd -> $LAST_RES"
      case "$LAST_RES" in
        PASS*) return 0 ;;
        *) return 1 ;;
      esac
    fi
    if ! kill -0 "$APP_PID" 2>/dev/null; then
      echo "  [cmd $seq] FAIL: DemoApp (pid=$APP_PID) died while running '$cmd'"
      return 1
    fi
    sleep 0.1
  done
  echo "  [cmd $seq] FAIL: timed out after ${timeoutSec}s waiting for '$cmd'"
  return 1
}

wait_exit() {
  local pid=$1 limit=${2:-60} t0=$SECONDS
  while [ $((SECONDS - t0)) -lt "$limit" ]; do
    if ! kill -0 "$pid" 2>/dev/null; then
      return 0
    fi
    sleep 0.2
  done
  echo "FAIL: process $pid did not exit within ${limit}s"
  return 1
}

wait_lifecycle() {
  local event=$1 prevCount=$2 limit=${3:-30} t0=$SECONDS
  local lf="$CTL_DIR/lifecycle.$APP_PID.log"
  while [ $((SECONDS - t0)) -lt "$limit" ]; do
    local cur=0
    if [ -f "$lf" ]; then
      cur=$(grep -c "LIFECYCLE: $event" "$lf" 2>/dev/null || true)
    fi
    if [ "$cur" -gt "$prevCount" ]; then
      echo "  confirmed UIApplicationDelegate callback: LIFECYCLE: $event (count=$cur)"
      return 0
    fi
    sleep 0.2
  done
  echo "FAIL: did not observe LIFECYCLE: $event within ${limit}s"
  return 1
}

do_delivery_exchange() {
  local peerWork=$1 a2bPrefix=$2 b2aPrefix=$3 label=$4
  local eventsFile="$peerWork/peer-events.jsonl"
  local sendsFile="$peerWork/peer-sends-${b2aPrefix}.jsonl"
  local a2bHex
  a2bHex=$(hex "${a2bPrefix}-")

  # Background host sender: sends b2a messages every 1 s until killed.
  (
    local n=0
    while [ "$n" -lt 90 ]; do
      printf '%s-%02d' "$b2aPrefix" "$n" >"$peerWork/b2a.bin"
      peer_ctl call delivery_module send content_topic=/lcn/m27/b2a/proto "payload=@$peerWork/b2a.bin" \
        >>"$sendsFile" 2>&1 || true
      n=$((n + 1))
      sleep 1
    done
  ) &
  local senderPid=$!
  echo "$senderPid" >>"$work/bg_pids"

  # App sends a2b until host's event stream hears it (up to 30 tries, 2 s apart).
  local hostHeard=0 try=1
  while [ "$try" -le 30 ]; do
    send_cmd "step $label|delivery-send|/lcn/m27/a2b/proto ${a2bPrefix}-$(printf '%02d' "$try")" 60 || {
      kill "$senderPid" >/dev/null 2>&1 || true
      return 1
    }
    sleep 1.5
    if grep -q "$a2bHex" "$eventsFile" 2>/dev/null; then
      hostHeard=1
      break
    fi
    try=$((try + 1))
  done

  # App waits for host's b2a message.
  local appHeard=0
  if send_cmd "step $label|delivery-wait|/lcn/m27/b2a/proto 60 ${b2aPrefix}-" 90; then
    appHeard=1
  fi

  kill "$senderPid" >/dev/null 2>&1 || true
  wait "$senderPid" 2>/dev/null || true

  echo "  delivery exchange ($label): host_heard_a2b=$hostHeard app_heard_b2a=$appHeard"
  if [ "$hostHeard" = 1 ]; then
    echo "  host event sample: $(grep "$a2bHex" "$eventsFile" | head -1 | cut -c1-300)"
  fi
  [ "$hostHeard" = 1 ] && [ "$appHeard" = 1 ]
}

list_demo_crash_reports() {
  local dir="$HOME/Library/Logs/DiagnosticReports"
  if [ -d "$dir" ]; then
    find "$dir" -maxdepth 2 -type f \( -name 'DemoApp*.ips' -o -name 'DemoApp*.crash' \) 2>/dev/null | sort
  fi
}

run() {
  echo "=== M2.7 iOS Demo App Build & Full §5 Acceptance ==="
  echo "Xcode: $("$xcrun" xcodebuild -version | tr '\n' ' ')"
  echo "simSdk: $simSdk"
  echo "devSdk: $devSdk"

  echo ""
  echo "== 1. Build all 5 upstream iOS libraries (iphoneos arm64 + iphonesimulator arm64)"
  build_or_cache_fw runtime "$buildRuntime" "iphonesimulator/LogosRuntime.framework/LogosRuntime"
  build_or_cache_fw storage "$buildStorage" "iphonesimulator/LogosStorageModule.framework/LogosStorageModule"
  build_or_cache_fw delivery "$buildDelivery" "iphonesimulator/LogosDeliveryModule.framework/LogosDeliveryModule"
  build_or_cache_fw rln "$buildRln" "aarch64-apple-ios-sim/liblogos_rln_module.dylib"
  build_or_cache_fw openmetrics "$buildOpenmetrics" "aarch64-apple-ios-sim/logos_openmetrics_module.framework/logos_openmetrics_module"

  echo ""
  echo "== 2. Build & audit LogosDemoModule.framework (iphoneos + iphonesimulator)"
  cp -R "$kit/src" "$work/demo-src"
  chmod -R u+w "$work/demo-src"
  demoPaths=()
  while read -r p; do demoPaths+=("$p"); done < <(sed -n 's/^--path:"\(.*\)"$/--path:\1/p' "$work/demo-src/nimble.paths")
  build_demo_fw iphoneos "$devSdk" "$devTarget" ios iPhoneOS
  build_demo_fw iphonesimulator "$simSdk" "$simTarget" ios-simulator iPhoneSimulator

  echo ""
  echo "== 3. Full G106 isolation checks across all 6 libraries (iphonesimulator + iphoneos)"
  local isoSim=0 isoDev=0
  check_isolation_slice iphonesimulator iphonesimulator aarch64-apple-ios-sim aarch64-apple-ios-sim && isoSim=1
  check_isolation_slice iphoneos iphoneos aarch64-apple-ios aarch64-apple-ios && isoDev=1
  if [ "$isoSim" != 1 ] || [ "$isoDev" != 1 ]; then
    echo "ISOLATION_FAILED"
    return 1
  fi
  echo "ISOLATION_OK (both iphonesimulator and iphoneos passed)"

  echo ""
  echo "== 4. Build DemoApp.app (Swift UIKit + demo_host.c + 5 static tables + 6 embedded libs)"
  APP_BUNDLE="$out/app/DemoApp.app"
  local appFw="$APP_BUNDLE/Frameworks"
  rm -rf "$APP_BUNDLE"
  mkdir -p "$appFw" "$work/obj"

  cp -R "$out/frameworks/runtime/iphonesimulator/LogosRuntime.framework" "$appFw/"
  cp -R "$out/frameworks/demo/iphonesimulator/LogosDemoModule.framework" "$appFw/"
  cp -R "$out/frameworks/storage/iphonesimulator/LogosStorageModule.framework" "$appFw/"
  cp -R "$out/frameworks/delivery/iphonesimulator/LogosDeliveryModule.framework" "$appFw/"
  cp -R "$out/frameworks/openmetrics/aarch64-apple-ios-sim/logos_openmetrics_module.framework" "$appFw/"
  cp "$out/frameworks/rln/aarch64-apple-ios-sim/liblogos_rln_module.dylib" "$appFw/"
  cp "$kit/ios/Info.plist" "$APP_BUNDLE/Info.plist"

  for f in "$kit/c/demo_host.c" "$kit"/gen/*_static.c; do
    "$clang" -target "$simTarget" -isysroot "$simSdk" -std=c11 -Wall -Werror \
      -I "$kit/gen" -I "$kit/c" -c "$f" -o "$work/obj/$(basename "$f" .c).o"
  done

  # Compile DemoApp.swift to an object file (omitting Swift 5.6 back-deploy compatibility
  # shims that link `_dlsym`), then link with Xcode's clang against all 6 libraries.
  "$swiftc" \
    -O \
    -swift-version 5 \
    -target "$simTarget" \
    -sdk "$simSdk" \
    -import-objc-header "$kit/ios/DemoBridge.h" \
    -I "$kit/c" \
    -parse-as-library \
    -emit-object \
    -Xfrontend -disable-autolinking-runtime-compatibility \
    -Xfrontend -disable-autolinking-runtime-compatibility-concurrency \
    -Xfrontend -disable-autolinking-runtime-compatibility-dynamic-replacements \
    "$kit/ios/DemoApp.swift" \
    -o "$work/obj/DemoApp.o"

  local swiftLibDir
  swiftLibDir="$(dirname "$(dirname "$swiftc")")/lib/swift/iphonesimulator"
  "$clang" \
    -target "$simTarget" \
    -isysroot "$simSdk" \
    "$work/obj/"*.o \
    -L "$swiftLibDir" \
    -L "$simSdk/usr/lib/swift" \
    -F "$appFw" \
    -framework UIKit \
    -framework Foundation \
    -framework LogosRuntime \
    -framework LogosDemoModule \
    -framework LogosStorageModule \
    -framework LogosDeliveryModule \
    -framework logos_openmetrics_module \
    -L "$appFw" \
    -llogos_rln_module \
    -Wl,-rpath,@executable_path/Frameworks \
    -Wl,-dead_strip \
    -o "$APP_BUNDLE/DemoApp"

  echo "DemoApp LC_BUILD_VERSION:"
  otool_ -l "$APP_BUNDLE/DemoApp" | grep -A4 LC_BUILD_VERSION | sed 's/^/  /'
  echo "DemoApp links:"
  otool_ -L "$APP_BUNDLE/DemoApp" | tail -n +2 | sed 's/^\t*/  /'
  echo "DemoApp undefined dlopen/dlsym/dlvsym (none expected):"
  if nm_ -u "$APP_BUNDLE/DemoApp" | grep -wE '_dlopen|_dlsym|_dlvsym'; then
    echo "FAIL: DemoApp references dlopen/dlsym/dlvsym!"
    return 1
  fi
  echo "  none (0 matches)"

  echo ""
  echo "== 5. Start host Mac desktop peer logosd + generate 8 MiB C2 seed object"
  local seedBytes=$((8 * 1024 * 1024))
  local seedHex="c2beef01"
  local seedFile="$work/c2-seed-8m.bin"
  "$demoTools/bin/gen-seed-file" "$seedFile" "$seedBytes" "$seedHex"
  echo "generated deterministic seed file: $seedBytes bytes (seed 0x$seedHex)"

  local peer1Work="$work/peer1"
  start_host_peer "$peer1Work" "$seedFile"

  echo ""
  echo "== 6. Create throwaway iOS Simulator (newest iOS runtime) & install read-only Bundle config"
  local runtimes runtime device
  runtimes=$("$xcrun" simctl list runtimes -j)
  runtime=$(jq -r '[.runtimes[] | select(.isAvailable and (.identifier | test("SimRuntime\\.iOS-[0-9]+-[0-9]+$")))]
    | sort_by(.version | split(".") | map(tonumber)) | last | .identifier // empty' <<<"$runtimes")
  [ -n "$runtime" ] || { echo "FAIL: no available iOS simulator runtime"; return 1; }
  device=$(jq -r --arg r "$runtime" '.runtimes[] | select(.identifier == $r)
    | [.supportedDeviceTypes[] | select(.productFamily == "iPhone")] | first | .identifier // empty' <<<"$runtimes")
  [ -n "$device" ] || { echo "FAIL: no iPhone device type for $runtime"; return 1; }

  UDID=$("$xcrun" simctl create "lcn-m27-demo-$$" "$device" "$runtime")
  echo "$UDID" >"$work/udid"
  echo "booting $device on $runtime ($UDID)"
  "$xcrun" simctl boot "$UDID"
  if ! timeout 300 "$xcrun" simctl bootstatus "$UDID" -b >/dev/null; then
    echo "WARNING: bootstatus timed out; proceeding"
  fi

  # Initial install to allocate container UUID, then bake read-only app-config.cbor into Bundle.main.
  codesign_bundle "$APP_BUNDLE"
  "$xcrun" simctl install "$UDID" "$APP_BUNDLE"
  DATA_DIR=$("$xcrun" simctl get_app_container "$UDID" "$bundleId" data)
  echo "allocated app data container: $DATA_DIR"
  CTL_DIR="$DATA_DIR/Library/Caches/lcn-ctl"
  LOG_DIR="$DATA_DIR/Library/Caches/lcn-logs"
  echo "$LOG_DIR" >"$work/log_dir"
  local persistCid="$DATA_DIR/Library/Application Support/lcn/persist.cid"

  install_bundle_config "$PEER_DELIVERY_ADDR" "$PEER_STORAGE_SPR"

  echo ""
  echo "== 7. §5 Step 1: Launch DemoApp & verify all 5 instances running + host rules + backup exclusion"
  launch_app
  local rssIdlePs
  rssIdlePs=$(ps -o rss= -p "$APP_PID" | tr -d ' ')
  echo "STEP 7 (idle) host ps RSS: ${rssIdlePs} KiB (pid=$APP_PID)"
  grep -E '(read-only bundle config|iOS backup exclusion|SIGPIPE|RLIMIT_NOFILE|every instance running|signal dispositions)' "$LOG_DIR/demo.log" | sed 's/^/  /'
  grep -q 'read-only bundle config:' "$LOG_DIR/demo.log" || { echo "FAIL: missing read-only bundle config log"; return 1; }
  grep -q 'isExcludedFromBackup=true' "$LOG_DIR/demo.log" || { echo "FAIL: missing backup exclusion confirmation"; return 1; }
  echo "STEP_1_OK"

  echo ""
  echo "== 8. §5 Step 2: Storage 1 MiB round-trip & persist.cid"
  send_cmd "step step 2|storage|"
  send_cmd "step step 2|storage-put-1m|$persistCid"
  echo "STEP_2_OK"

  echo ""
  echo "== 9. §5 Step 3 (Delivery bidirectional) + Step 8 (C2 concurrent 8 MiB Storage fetch)"
  send_cmd "step step 3|delivery-info|"
  send_cmd "step step 3|delivery-subscribe|/lcn/m27/b2a/proto"
  send_cmd "step step 8 (C2)|storage-connect|$PEER_STORAGE_ID $PEER_STORAGE_ADDR"
  send_cmd "step step 8 (C2)|storage-fetch|$SEED_CID"
  local dlId
  dlId=$(printf '%s\n' "$LAST_RES" | awk '{print $2}')
  echo "C2 storage download started in flight: cid=$SEED_CID download_id=$dlId"

  do_delivery_exchange "$peer1Work" "m27-a2b" "m27-b2a" "step 3"

  send_cmd "step step 8 (C2)|storage-fetch-status|$SEED_CID $dlId"
  send_cmd "step step 8 (C2)|storage-fetched-seed|$SEED_CID $dlId $seedBytes $seedHex" 360
  echo "STEP_3_AND_C2_OK"

  echo ""
  echo "== 10. §5 Step 7: Memory, fds, threads, RLIMIT_NOFILE & G340 signals after Step 3"
  send_cmd "snapshot after step 3"
  local rssStep3Ps
  rssStep3Ps=$(ps -o rss= -p "$APP_PID" | tr -d ' ')
  echo "STEP 7 (after step 3) host ps RSS: ${rssStep3Ps} KiB (pid=$APP_PID)"
  grep -A2 '== after step 3' "$LOG_DIR/demo.log" | sed 's/^/  /'
  echo "STEP_7_OK"

  echo ""
  echo "== 11. §5 Step 4: RLN keystore open (no registries) -> validate_proof not_ready"
  send_cmd "step step 4|rln|"
  echo "STEP_4_OK"

  echo ""
  echo "== 12. §5 Step 5: OpenMetrics plain native TCP GET 127.0.0.1:<port>/metrics"
  send_cmd "openmetrics"
  echo "STEP_5_OK"

  echo ""
  echo "== 13. §5 Step 6a Run A: 60 s Background & Resume (host alive) + storage verify + fresh delivery"
  local bgCount fgCount lfFile="$CTL_DIR/lifecycle.$APP_PID.log"
  bgCount=$(grep -c 'LIFECYCLE: applicationDidEnterBackground' "$lfFile" 2>/dev/null || true)
  "$xcrun" simctl launch "$UDID" com.apple.Preferences >/dev/null
  wait_lifecycle "applicationDidEnterBackground" "$bgCount" 30
  echo "  sleeping 60 s in background (host alive)..."
  sleep 30
  kill -0 "$APP_PID" || { echo "FAIL: DemoApp died at 30 s background (Run A)"; return 1; }
  echo "  t+30s: DemoApp (pid=$APP_PID) still alive"
  sleep 30
  kill -0 "$APP_PID" || { echo "FAIL: DemoApp died at 60 s background (Run A)"; return 1; }
  echo "  t+60s: DemoApp (pid=$APP_PID) still alive; bringing to foreground"

  fgCount=$(grep -c 'LIFECYCLE: applicationWillEnterForeground' "$lfFile" 2>/dev/null || true)
  "$xcrun" simctl launch "$UDID" "$bundleId" >/dev/null
  wait_lifecycle "applicationWillEnterForeground" "$fgCount" 30
  send_cmd "step step 6a-A|storage-verify-1m|$persistCid"
  send_cmd "step step 6a-A|delivery-clear|"
  do_delivery_exchange "$peer1Work" "m27-resume-a2b" "m27-resume-b2a" "step 6a-A"
  echo "STEP_6A_RUN_A_OK"

  echo ""
  echo "== 14. §5 Step 6a Run B: 60 s Background & Resume with [F3] host desktop node stopped mid-background"
  bgCount=$(grep -c 'LIFECYCLE: applicationDidEnterBackground' "$lfFile" 2>/dev/null || true)
  "$xcrun" simctl launch "$UDID" com.apple.Preferences >/dev/null
  wait_lifecycle "applicationDidEnterBackground" "$bgCount" 30
  echo "  sleeping 10 s in background, then stopping host logosd [F3]..."
  sleep 10
  stop_host_peer
  echo "  host Mac logosd stopped mid-background; sleeping remaining 50 s..."
  sleep 50
  kill -0 "$APP_PID" || { echo "FAIL: DemoApp died after host stopped during background ([F3] SIGPIPE violation!)"; return 1; }
  echo "  t+60s: DemoApp (pid=$APP_PID) STILL ALIVE after host peer stopped [F3]"

  fgCount=$(grep -c 'LIFECYCLE: applicationWillEnterForeground' "$lfFile" 2>/dev/null || true)
  "$xcrun" simctl launch "$UDID" "$bundleId" >/dev/null
  wait_lifecycle "applicationWillEnterForeground" "$fgCount" 30
  send_cmd "step step 6a-B|storage-verify-1m|$persistCid"
  send_cmd "snapshot after step 6a-B (F3 resume)"
  send_cmd "shutdown 0"
  wait_exit "$APP_PID" 60
  grep -q 'DEMO_CLEAN_SHUTDOWN exit=0' "$LOG_DIR/demo.log" || { echo "FAIL: missing DEMO_CLEAN_SHUTDOWN exit=0 after 6a-B"; return 1; }
  echo "STEP_6A_RUN_B_F3_OK"

  echo ""
  echo "== 15. §5 Step 6b: 10x Clean Shutdown (_exit(0)) & 0 DiagnosticReports"
  list_demo_crash_reports >"$work/crashes-before-6b.txt"
  local iter beforeClean afterClean
  for iter in $(seq 1 10); do
    beforeClean=$(grep -c 'DEMO_CLEAN_SHUTDOWN exit=0' "$LOG_DIR/demo.log" 2>/dev/null || true)
    echo "-- 6b clean shutdown iteration $iter/10"
    launch_app
    send_cmd "shutdown 0"
    wait_exit "$APP_PID" 60
    afterClean=$(grep -c 'DEMO_CLEAN_SHUTDOWN exit=0' "$LOG_DIR/demo.log" 2>/dev/null || true)
    if [ "$afterClean" -ne $((beforeClean + 1)) ]; then
      echo "FAIL: iteration $iter did not record DEMO_CLEAN_SHUTDOWN exit=0 (before=$beforeClean after=$afterClean)"
      return 1
    fi
  done
  list_demo_crash_reports >"$work/crashes-after-6b.txt"
  local newCrashes6b
  newCrashes6b=$(comm -13 "$work/crashes-before-6b.txt" "$work/crashes-after-6b.txt")
  if [ -n "$newCrashes6b" ]; then
    echo "FAIL: new DiagnosticReports during 10x clean shutdown:"
    printf '%s\n' "$newCrashes6b"
    return 1
  fi
  echo "STEP_6B_10X_CLEAN_SHUTDOWN_OK (0 new crash reports)"

  echo ""
  echo "== 16. §5 Step 6c: Restart host logosd & 10x Kill Test (kill -9) [F2]"
  local peer2Work="$work/peer2"
  start_host_peer "$peer2Work"
  install_bundle_config "$PEER_DELIVERY_ADDR" "$PEER_STORAGE_SPR"

  for iter in $(seq 1 10); do
    echo "-- 6c kill-9 iteration $iter/10"
    launch_app
    send_cmd "step step 6c-$iter|storage-put-1m|$persistCid"
    send_cmd "step step 6c-$iter|delivery-info|"
    echo "  sending kill -9 to DemoApp (pid=$APP_PID)"
    kill -9 "$APP_PID" 2>/dev/null || true
    "$xcrun" simctl terminate "$UDID" "$bundleId" >/dev/null 2>&1 || true
    wait_exit "$APP_PID" 30
    launch_app
    send_cmd "step step 6c-$iter-verify|storage-verify-1m|$persistCid"
    send_cmd "shutdown 0"
    wait_exit "$APP_PID" 60
  done

  list_demo_crash_reports >"$work/crashes-final.txt"
  local newCrashesFinal
  newCrashesFinal=$(comm -13 "$work/crashes-before-6b.txt" "$work/crashes-final.txt")
  if [ -n "$newCrashesFinal" ]; then
    echo "FAIL: new DiagnosticReports appeared:"
    printf '%s\n' "$newCrashesFinal"
    return 1
  fi
  echo "STEP_6C_10X_KILL_TEST_OK (0 new crash reports)"

  stop_host_peer

  # Archive logs before simulator cleanup deletes the app container.
  mkdir -p "$out/logs"
  cp "$LOG_DIR/demo.log" "$out/logs/demo.log" 2>/dev/null || true
  cp "$LOG_DIR/runtime-stderr.log" "$out/logs/runtime-stderr.log" 2>/dev/null || true
  echo ""
  echo "== Archived demo.log ($(wc -l <"$out/logs/demo.log" | tr -d ' ') lines) and runtime-stderr.log ($(wc -l <"$out/logs/runtime-stderr.log" | tr -d ' ') lines)"
  echo "=== Summary Metrics ==="
  echo "  RSS idle (ps): ${rssIdlePs} KiB"
  echo "  RSS after step 3 (ps): ${rssStep3Ps} KiB"
  grep -E '(^== before create|^== every instance running|^== after step 3|^host rule|iOS backup exclusion|read-only bundle config)' "$out/logs/demo.log" | head -n 25 | sed 's/^/  /'
  echo ""
  echo "DEMO_IOS_OK"
}

run 2>&1 | tee "$out/transcript.txt"
grep -q '^DEMO_IOS_OK$' "$out/transcript.txt"
