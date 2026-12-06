# Body of `nix run .#demo-android [DIR]` (mobile plan §4 M2.7, §5; Fable rulings [F2], [F3],
# G106, G925). Expects nix/demo-android.nix to set:
#   sdk jdk demoX86 demoArm64 DEMO_TOOLS LOGOSD_PKG LOGOSCTL MODULE_HOST
#   STORAGE_PKG DELIVERY_PKG RLN_PKG OPENMETRICS_PKG FETCH_CDDL METRICS_CDDL
#   appId systemImage

out=${1:-build/demo-android}
mkdir -p "$out"
out=$(cd "$out" && pwd)

if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
  echo "demo-android: /dev/kvm is not usable by $(id -un)" >&2
  exit 1
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/lcn-m27-android-XXXXXX")
export ANDROID_SDK_ROOT="$sdk/libexec/android-sdk"
export ANDROID_HOME="$ANDROID_SDK_ROOT"
export ANDROID_USER_HOME="$work/user"
export ANDROID_AVD_HOME="$work/avd"
mkdir -p "$ANDROID_USER_HOME" "$ANDROID_AVD_HOME" "$work/peer-files"

bt=""
for d in "$ANDROID_SDK_ROOT"/build-tools/*; do
  if [ -x "$d/zipalign" ]; then
    bt=$d
  fi
done
[ -n "$bt" ] || { echo "demo-android: no build-tools with zipalign under $ANDROID_SDK_ROOT/build-tools" >&2; exit 1; }

# Close all inherited fds > 2 so adb/emulator/logosd never hold caller locks (e.g. flock/slot.sh).
bare() {
  local fd
  for fd in "/proc/$BASHPID/fd"/*; do
    fd=${fd##*/}
    if [ "$fd" -gt 2 ]; then
      exec {fd}>&-
    fi
  done
  exec "$@"
}

adb() { # adb SECONDS ARG...
  (bare timeout --foreground -k 10 "$1" "$ANDROID_SDK_ROOT/platform-tools/adb" "${@:2}") </dev/null
}

adb_in() { # adb_in SECONDS ARG... < STDIN
  (bare timeout --foreground -k 10 "$1" "$ANDROID_SDK_ROOT/platform-tools/adb" "${@:2}")
}

unused() { # unused PORT
  ! (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null
}

hex() {
  printf '%s' "$1" | od -An -tx1 | tr -d ' \n'
}

export ADB_LOCAL_TRANSPORT_MAX_PORT=5554
for port in $(shuf -i 20000-29999 -n 20); do
  if unused "$port"; then
    export ANDROID_ADB_SERVER_PORT="$port"
    break
  fi
done

# [G272; G560] Ensure logosctl/module_host are owned by root or current user.
owner=$(stat -L -c %u "$LOGOSCTL")
if [ "$owner" != 0 ] && [ "$owner" != "$(id -u)" ]; then
  cp -r "$LOGOSD_PKG" "$work/logosd"
  chmod -R u+w "$work/logosd"
  cp "$LOGOSCTL" "$work/logosd/bin/logosctl"
  LOGOSCTL="$work/logosd/bin/logosctl"
  MODULE_HOST="$work/logosd/libexec/logos-core/logos-module-host"
fi

peer_dir=""
peer_stream=""
host_sender_pid=""
emulator=""

ctl() {
  "$LOGOSCTL" --session-dir "$peer_dir" --json --timeout 120000 "$@"
}

ctl_ok() { # ctl_ok JQ_FILTER WHAT ARGS...
  local filter=$1 what=$2 out_json
  shift 2
  out_json=$(ctl "$@" 2>&1) || true
  if [ "$(printf '%s' "$out_json" | jq -r '.status // empty' 2>/dev/null)" = ok ]; then
    printf '%s\n' "$out_json" | jq -c "$filter"
  else
    echo "ERROR: $what failed: $out_json"
    return 1
  fi
}

stop_host_sender() {
  if [ -n "$host_sender_pid" ]; then
    kill "$host_sender_pid" 2>/dev/null || true
    wait "$host_sender_pid" 2>/dev/null || true
    host_sender_pid=""
  fi
}

stop_peer() {
  stop_host_sender
  if [ -n "$peer_stream" ]; then
    kill "$peer_stream" 2>/dev/null || true
    wait "$peer_stream" 2>/dev/null || true
    peer_stream=""
  fi
  if [ -n "$peer_dir" ] && [ -d "$peer_dir" ]; then
    ctl daemon stop --wait >/dev/null 2>&1 || true
  fi
}

cleanup() {
  stop_peer
  if [ -n "$emulator" ]; then
    adb 20 emu kill >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do
      kill -0 "$emulator" 2>/dev/null || break
      sleep 1
    done
    kill -9 "$emulator" 2>/dev/null || true
    wait "$emulator" 2>/dev/null || true
  fi
  adb 20 kill-server >/dev/null 2>&1 || true
  cp "$work/emulator.log" "$out/emulator.log" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

PEER_DELIVERY_QUIC_EMU=""
PEER_STORAGE_ID=""
PEER_STORAGE_ADDR_EMU=""
PEER_STORAGE_SPR=""
PEER_SEQ=0

start_peer() { # start_peer LABEL
  local label=$1
  local peer_cfg state maddrs peer_id quic debug node sp_addr
  stop_peer
  PEER_SEQ=$((PEER_SEQ + 1))
  peer_dir="$work/peer-$PEER_SEQ"
  peer_cfg="$work/peer-$PEER_SEQ.cbor"
  echo "-- starting host desktop logosd ($label) in $peer_dir"
  "$DEMO_TOOLS/bin/demo-peer-config" \
    --out "$peer_cfg" \
    --delivery-pkg "$DELIVERY_PKG" \
    --storage-pkg "$STORAGE_PKG" \
    --module-host "$MODULE_HOST" \
    --fetch-cddl "$FETCH_CDDL" \
    --metrics-cddl "$METRICS_CDDL" \
    --import-root "$work/peer-files" \
    --listen-ip 127.0.0.1 \
    --storage-extip 10.0.2.2

  ctl_ok '{status, development: .result.development}' "logosctl init" \
    init --development --config "@$peer_cfg" || return 1
  ctl_ok '{status, pid: .result.pid}' "logosctl daemon start" \
    daemon start --wait-ready --log-level info || return 1
  ctl_ok '{status, state: .result.state}' "logosctl module wait delivery_module" \
    module wait delivery_module --state ready || return 1

  state=""
  for _ in $(seq 1 120); do
    state=$(ctl call delivery_module node_state | jq -r '.result.state // empty')
    [ "$state" = running ] && break
    sleep 0.5
  done
  [ "$state" = running ] || { echo "ERROR: host delivery node_state=$state"; return 1; }

  maddrs=$(ctl call delivery_module node_info field=multiaddrs | jq -r '.result.value')
  peer_id=$(ctl call delivery_module node_info field=peer-id | jq -r '.result.value')
  quic=$(printf '%s\n' "$maddrs" | grep -oE '/ip4/127\.0\.0\.1/udp/[0-9]+/quic-v1' | head -1)
  [ -n "$quic" ] || { echo "ERROR: host delivery has no QUIC addr: $maddrs"; return 1; }
  PEER_DELIVERY_QUIC_EMU="${quic/127.0.0.1/10.0.2.2}/p2p/$peer_id"
  echo "host delivery QUIC (emulator NAT): $PEER_DELIVERY_QUIC_EMU"

  ctl_ok '{status, state: .result.state}' "logosctl module wait storage_module" \
    module wait storage_module --state ready || return 1
  node=""
  for _ in $(seq 1 240); do
    node=$(ctl call storage_module status | jq -r '.result.node // empty')
    [ "$node" = running ] && break
    sleep 0.5
  done
  [ "$node" = running ] || { echo "ERROR: host storage node=$node"; return 1; }

  debug=$(ctl call storage_module debug)
  PEER_STORAGE_ID=$(printf '%s' "$debug" | jq -r '.result.peer_id // empty')
  sp_addr=$(printf '%s' "$debug" | jq -r '.result.addrs[]?' | grep -E '^/ip4/(127\.0\.0\.1|10\.0\.2\.2)/tcp/[0-9]+$' | head -1)
  PEER_STORAGE_SPR=$(printf '%s' "$debug" | jq -r '.result.spr // empty')
  [ -n "$PEER_STORAGE_ID" ] && [ -n "$sp_addr" ] && [ -n "$PEER_STORAGE_SPR" ] || {
    echo "ERROR: host storage debug missing fields: $debug"
    return 1
  }
  PEER_STORAGE_ADDR_EMU="${sp_addr/127.0.0.1/10.0.2.2}"
  echo "host storage peer_id=$PEER_STORAGE_ID addr=$PEER_STORAGE_ADDR_EMU"

  ctl call delivery_module subscribe content_topic=/lcn/m27/a2b/proto | jq -c .
  : > "$work/peer-events.jsonl"
  (bare "$LOGOSCTL" --session-dir "$peer_dir" --json subscribe delivery_module message_received --for 1800s \
    >> "$work/peer-events.jsonl" 2> "$work/peer-events.err") &
  peer_stream=$!
}

pack_and_install_apk() { # pack_and_install_apk LABEL
  local label=$1
  echo "-- packing read-only assets/app-config.cbor into APK ($label)"
  rm -rf "$work/pack" "$work/app-unsigned.apk" "$work/app-aligned.apk" "$work/m27-demo.apk"
  mkdir -p "$work/pack/assets"

  "$DEMO_TOOLS/bin/demo-config" \
    --out "$work/pack/assets/app-config.cbor" \
    --base "/data/user/0/$appId/files/run" \
    --delivery-peer "$PEER_DELIVERY_QUIC_EMU" \
    --storage-bootstrap "$PEER_STORAGE_SPR" \
    --storage-pkg "$STORAGE_PKG" \
    --delivery-pkg "$DELIVERY_PKG" \
    --rln-pkg "$RLN_PKG" \
    --openmetrics-pkg "$OPENMETRICS_PKG" \
    --fetch-cddl "$FETCH_CDDL" \
    --metrics-cddl "$METRICS_CDDL" \
    --listen-ip 0.0.0.0 \
    --openmetrics-port 0 \
    --android-transport

  cp "$demoX86/apk-template.apk" "$work/app-unsigned.apk"
  chmod u+w "$work/app-unsigned.apk"
  (cd "$work/pack" && zip -q -0 "$work/app-unsigned.apk" assets/app-config.cbor)
  "$bt/zipalign" -f -P 16 4 "$work/app-unsigned.apk" "$work/app-aligned.apk"
  JAVA_HOME="$jdk" "$bt/apksigner" sign \
    --key "$demoX86/debug-key.pk8" \
    --cert "$demoX86/debug-cert.pem" \
    --out "$work/m27-demo.apk" \
    "$work/app-aligned.apk"
  JAVA_HOME="$jdk" "$bt/apksigner" verify "$work/m27-demo.apk"
  "$bt/zipalign" -c -P 16 4 "$work/m27-demo.apk"
  echo "apksigner verify + zipalign -c -P 16 4: OK"

  adb 300 install -r -t "$work/m27-demo.apk" | tr -d '\r'
  adb 30 shell pm grant "$appId" android.permission.POST_NOTIFICATIONS >/dev/null 2>&1 || true
}

app_pid() {
  adb 20 shell pidof "$appId" 2>/dev/null | tr -d '\r' | awk '{print $1}'
}

wait_process_exit() { # wait_process_exit OLD_PID TIMEOUT_S
  local old_pid=$1 timeout_s=$2 end cur
  end=$((SECONDS + timeout_s))
  while [ "$SECONDS" -lt "$end" ]; do
    cur=$(app_pid || true)
    if [ -z "$cur" ] || [ "$cur" != "$old_pid" ]; then
      return 0
    fi
    sleep 0.5
  done
  return 1
}

LAST_PID=""
launch_and_wait_started() { # launch_and_wait_started TIMEOUT_S
  local timeout_s=${1:-120} end started_text rc pid
  adb 30 shell "run-as $appId sh -c 'rm -f files/state/started files/cmd/req files/cmd/res.*'" >/dev/null 2>&1 || true
  adb 60 shell am start -W -n "$appId/.MainActivity" | tr -d '\r'
  end=$((SECONDS + timeout_s))
  started_text=""
  while [ "$SECONDS" -lt "$end" ]; do
    started_text=$(adb 20 shell "run-as $appId cat files/state/started" 2>/dev/null | tr -d '\r' || true)
    if printf '%s\n' "$started_text" | grep -q '^RC='; then
      break
    fi
    sleep 1
  done
  if [ -z "$started_text" ]; then
    echo "ERROR: app did not write files/state/started within ${timeout_s}s"
    adb 30 logcat -d | tr -d '\r' | grep -E "$appId|M27Demo|FATAL|AndroidRuntime|DEBUG" | tail -60 || true
    return 1
  fi
  pid=$(printf '%s\n' "$started_text" | sed -n 's/^PID=//p' | head -1)
  rc=$(printf '%s\n' "$started_text" | sed -n 's/^RC=//p' | head -1)
  LAST_PID=$pid
  echo "app started: pid=$pid rc=$rc"
  [ "$rc" = 0 ]
}

CMD_SEQ=0
CMD_RC=1
CMD_OUT=""
send_cmd() { # send_cmd OP LABEL STEP_NAME ARG TIMEOUT_S
  local op=$1 label=$2 step_name=$3 arg=$4 timeout_s=${5:-120}
  local id end res_text
  CMD_SEQ=$((CMD_SEQ + 1))
  id=$CMD_SEQ
  CMD_RC=1
  CMD_OUT=""
  printf '%s\n%s\n%s\n%s\n%s\n' "$id" "$op" "$label" "$step_name" "$arg" | \
    adb_in 30 shell -T "run-as $appId sh -c 'mkdir -p files/cmd && cat > files/cmd/req.tmp && mv files/cmd/req.tmp files/cmd/req'"
  end=$((SECONDS + timeout_s))
  res_text=""
  while [ "$SECONDS" -lt "$end" ]; do
    res_text=$(adb 20 shell "run-as $appId cat files/cmd/res.$id" 2>/dev/null | tr -d '\r' || true)
    if printf '%s\n' "$res_text" | grep -q '^RC='; then
      break
    fi
    sleep 0.5
  done
  if [ -z "$res_text" ]; then
    CMD_OUT="TIMEOUT after ${timeout_s}s waiting for cmd $id ($op $step_name)"
    echo "CMD[$id] $op [$label / $step_name]: FAIL ($CMD_OUT)"
    return 1
  fi
  CMD_RC=$(printf '%s\n' "$res_text" | sed -n '1s/^RC=//p')
  CMD_OUT=$(printf '%s\n' "$res_text" | sed '1d')
  echo "CMD[$id] $op [$label / $step_name]: rc=$CMD_RC | $CMD_OUT"
  [ "$CMD_RC" = 0 ]
}

dump_demo_log() { # dump_demo_log HEADER
  echo "--- $1 (files/logs/demo.log) ---"
  adb 30 shell "run-as $appId cat files/logs/demo.log" 2>/dev/null | tr -d '\r' || true
  local err_bytes
  err_bytes=$(adb 20 shell "run-as $appId wc -c files/logs/runtime-stderr.log" 2>/dev/null | tr -d '\r' | awk '{print $1}' || echo 0)
  echo "--- runtime-stderr.log size: ${err_bytes:-0} bytes ---"
}

show_meminfo() { # show_meminfo LABEL
  local label=$1 raw pss
  raw=$(adb 30 shell dumpsys meminfo "$appId" | tr -d '\r')
  pss=$(printf '%s\n' "$raw" | grep -E 'TOTAL PSS:|TOTAL ' | head -2)
  echo "meminfo [$label]:"
  printf '%s\n' "$pss" | sed 's/^/  /'
}

start_host_sender() { # start_host_sender PREFIX
  local prefix=$1
  stop_host_sender
  (
    n=0
    while [ "$n" -lt 80 ]; do
      printf '%s%02d' "$prefix" "$n" > "$work/b2a.bin"
      ctl call delivery_module send content_topic=/lcn/m27/b2a/proto "payload=@$work/b2a.bin" \
        >> "$work/peer-sends.jsonl" 2>&1 || true
      n=$((n + 1))
      sleep 2
    done
  ) &
  host_sender_pid=$!
}

send_app_to_host_and_verify() { # send_app_to_host_and_verify LABEL PREFIX
  local label=$1 prefix=$2 needle sent heard i
  needle=$(hex "$prefix")
  sent=0
  heard=0
  for i in $(seq 0 40); do
    if send_cmd step "$label" delivery-send "/lcn/m27/a2b/proto ${prefix}$(printf '%02d' "$i")" 30 >/dev/null; then
      sent=$((sent + 1))
    fi
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      if grep -q "$needle" "$work/peer-events.jsonl" 2>/dev/null; then
        heard=1
        break
      fi
      sleep 0.2
    done
    [ "$heard" = 1 ] && break
  done
  if [ "$heard" = 1 ]; then
    echo "$label (app -> host): PASS ($sent sends; host heard matching $prefix)"
    grep "$needle" "$work/peer-events.jsonl" | head -1 | cut -c1-300 | sed 's/^/  /'
    return 0
  else
    echo "$label (app -> host): FAIL ($sent sends; host heard nothing matching $prefix)"
    return 1
  fi
}

# Boot emulator
adb 60 start-server >"$work/adb.log" 2>&1 || { cat "$work/adb.log" >&2; exit 1; }
port=5586
for half in $(shuf -i 2793-2840); do
  port=$((2 * half))
  if unused "$port" && unused "$((port + 1))"; then
    break
  fi
done
export ANDROID_SERIAL="emulator-$port"
echo no | "$sdk/bin/avdmanager" create avd --force -n lcn-m27 -k "$systemImage" \
  -p "$ANDROID_AVD_HOME/lcn-m27.avd" >/dev/null
echo "demo-android: booting $systemImage on $ANDROID_SERIAL" >&2
bare "$ANDROID_SDK_ROOT/emulator/emulator" -avd lcn-m27 -port "$port" -memory 4096 -no-window \
  -no-audio -no-boot-anim -no-snapshot -gpu swiftshader_indirect -accel on \
  </dev/null >"$work/emulator.log" 2>&1 &
emulator=$!
end=$((SECONDS + 300))
until [ "$(adb 20 shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; do
  if ! kill -0 "$emulator" 2>/dev/null || [ "$SECONDS" -gt "$end" ]; then
    echo "demo-android: $ANDROID_SERIAL did not boot; tail of emulator.log:" >&2
    tail -30 "$work/emulator.log" >&2
    exit 1
  fi
  sleep 2
done
echo "demo-android: booted $ANDROID_SERIAL" >&2

run_all() {
  local failures=0
  local persist_cid="/data/user/0/$appId/files/persist.cid"
  local ep_dir="/data/user/0/$appId/files/run/work/endpoints"

  echo "================================================================"
  echo "== M2.7 ANDROID DEMO ACCEPTANCE (§5 steps 1-8)"
  echo "================================================================"
  echo "Android $(adb 20 shell getprop ro.build.version.release | tr -d '\r'), API $(adb 20 shell getprop ro.build.version.sdk | tr -d '\r'), ABI $(adb 20 shell getprop ro.product.cpu.abi | tr -d '\r'), SELinux $(adb 20 shell getenforce | tr -d '\r')"
  adb 20 shell uname -a | tr -d '\r'

  echo ""
  echo "== BUILD, MOBILE-AUDIT & G106 ISOLATION VERDICTS (x86_64 & arm64-v8a)"
  echo "--- x86_64 ---"
  grep -E 'MOBILE_AUDIT|exports == linker list|NEEDED:|cross-library|G106_ISOLATION|DEMO_ANDROID_x86_64_BUILT|libdemo_jni.so forbidden' "$demoX86/build.txt" || true
  echo "--- arm64-v8a ---"
  grep -E 'MOBILE_AUDIT|exports == linker list|NEEDED:|cross-library|G106_ISOLATION|DEMO_ANDROID_arm64_BUILT|libdemo_jni.so forbidden' "$demoArm64/build.txt" || true

  echo ""
  echo "== HOST DESKTOP PEER SETUP (logosd + 8 MiB C2 seed object)"
  start_peer "initial" || { failures=$((failures + 1)); return 1; }
  local seed_bytes=$((8 * 1024 * 1024))
  local seed_hex="5A17C0DE"
  local seed_file="$work/peer-files/m27-seed.bin"
  "$DEMO_TOOLS/bin/gen-seed-file" "$seed_file" "$seed_bytes" "$seed_hex"
  local up_json seed_cid
  up_json=$(ctl call storage_module upload_file "path=$seed_file")
  seed_cid=$(printf '%s' "$up_json" | jq -r '.result.cid // empty')
  if [ -z "$seed_cid" ]; then
    echo "ERROR: host storage upload_file failed: $up_json"
    failures=$((failures + 1))
    return 1
  fi
  echo "host seeded $seed_bytes bytes (seed 0x$seed_hex) as cid=$seed_cid"

  pack_and_install_apk "initial"
  adb 60 shell pm clear "$appId" | tr -d '\r'
  adb 30 shell pm grant "$appId" android.permission.POST_NOTIFICATIONS >/dev/null 2>&1 || true
  adb 20 shell input keyevent KEYCODE_WAKEUP >/dev/null 2>&1 || true
  adb 20 shell wm dismiss-keyguard >/dev/null 2>&1 || true

  echo ""
  echo "== STEP 1: Launch MainActivity -> DemoService (dataSync), read-only APK config, 5 instances running"
  local t1_start=$SECONDS
  if launch_and_wait_started 120; then
    echo "STEP_1_PASS (elapsed $((SECONDS - t1_start))s, pid=$LAST_PID)"
  else
    echo "STEP_1_FAIL"
    failures=$((failures + 1))
  fi
  local pid_a=$LAST_PID
  echo "ps -A (user, pid, SELinux label):"
  adb 20 shell ps -A -o USER,PID,LABEL,NAME | tr -d '\r' | grep -E "LABEL|$appId" || true
  echo "DemoService foreground state:"
  adb 20 shell dumpsys activity services "$appId" | tr -d '\r' | grep -E 'ServiceRecord|isForeground|foregroundServiceType|app=ProcessRecord' | head -10 || true

  echo ""
  echo "== STEP 7 (IDLE, after Step 1): PSS, fds, threads, RLIMIT_NOFILE"
  show_meminfo "idle (after step 1)"
  send_cmd snapshot "step 7 idle (after step 1)" "" "" 30 || failures=$((failures + 1))

  echo ""
  echo "== STEP 2: Storage 1 MiB round-trip + persist.cid"
  if send_cmd step "step 2" storage "" 120 && \
     send_cmd step "step 2 persist" storage-put-1m "$persist_cid" 120; then
    echo "STEP_2_PASS"
  else
    echo "STEP_2_FAIL"
    failures=$((failures + 1))
  fi

  echo ""
  echo "== STEP 8 (C2 START) + STEP 3 (DELIVERY BIDIRECTIONAL QUIC OVER 10.0.2.2) + STEP 8 (C2 FINISH)"
  local c2_ok=1
  local download_id=""
  if send_cmd step "step 8 C2 connect" storage-connect "$PEER_STORAGE_ID $PEER_STORAGE_ADDR_EMU" 60; then
    if send_cmd step "step 8 C2 fetch" storage-fetch "$seed_cid" 90; then
      download_id=$(printf '%s' "$CMD_OUT" | awk '{print $1}')
      echo "C2 download_id=$download_id"
      send_cmd step "step 8 C2 status (as step 3 begins)" storage-fetch-status "$seed_cid $download_id" 30 || c2_ok=0
    else
      c2_ok=0
    fi
  else
    c2_ok=0
  fi

  local step3_ok=1
  send_cmd step "step 3 delivery-info" delivery-info "" 90 || step3_ok=0
  if send_cmd step "step 3 subscribe" delivery-subscribe "/lcn/m27/b2a/proto" 60; then
    start_host_sender "m27-b2a-"
    if send_cmd step "step 3 host->app" delivery-wait "/lcn/m27/b2a/proto 120 m27-b2a-" 150; then
      echo "step 3 (host -> app): PASS"
    else
      echo "step 3 (host -> app): FAIL"
      step3_ok=0
    fi
    stop_host_sender
    send_app_to_host_and_verify "step 3" "m27-a2b-" || step3_ok=0
  else
    step3_ok=0
  fi

  if [ "$step3_ok" = 1 ]; then
    echo "STEP_3_PASS"
  else
    echo "STEP_3_FAIL"
    failures=$((failures + 1))
  fi

  if [ -n "$download_id" ]; then
    send_cmd step "step 8 C2 status (as step 3 ends)" storage-fetch-status "$seed_cid $download_id" 30 || c2_ok=0
    send_cmd step "step 8 C2 verify 8MiB seed" storage-fetched-seed "$seed_cid $download_id $seed_bytes $seed_hex" 360 || c2_ok=0
  else
    c2_ok=0
  fi
  if [ "$c2_ok" = 1 ]; then
    echo "STEP_8_C2_PASS"
  else
    echo "STEP_8_C2_FAIL"
    failures=$((failures + 1))
  fi

  echo ""
  echo "== STEP 7 (AFTER STEP 3): PSS, fds, threads, RLIMIT_NOFILE"
  show_meminfo "after step 3"
  send_cmd snapshot "step 7 after step 3" "" "" 30 || failures=$((failures + 1))

  echo ""
  echo "== STEP 4: RLN keystore open (no registries) + validate_proof -> not_ready"
  if send_cmd step "step 4" rln "" 60; then
    echo "STEP_4_PASS"
  else
    echo "STEP_4_FAIL"
    failures=$((failures + 1))
  fi

  echo ""
  echo "== STEP 5: OpenMetrics GET 127.0.0.1:<port>/metrics + G925 Android local-transport unix-stream"
  if send_cmd openmetrics "step 5" "" "" 60; then
    echo "STEP_5_PASS"
  else
    echo "STEP_5_FAIL"
    failures=$((failures + 1))
  fi
  send_cmd endpoints "after step 5 (G925 unix-stream)" "" "$ep_dir" 30 || failures=$((failures + 1))
  send_cmd snapshot "after steps 1-5 & 8 (G340 check)" "" "" 30 || failures=$((failures + 1))

  echo ""
  echo "== STEP 6a-A: 60 s Background & Resume (host alive) + fresh bidirectional delivery"
  local s6a_a_ok=1
  adb 20 shell input keyevent KEYCODE_HOME
  sleep 2
  adb 20 shell dumpsys activity services "$appId" | tr -d '\r' | grep -E 'ServiceRecord|isForeground|foregroundServiceType' | head -6 || true
  for t in 20 40 60; do
    sleep 20
    local cur_pid
    cur_pid=$(app_pid || true)
    echo "background Run A t=${t}s: pid=${cur_pid:-(none)} (expected $pid_a)"
    if [ "$cur_pid" != "$pid_a" ]; then
      echo "ERROR: process died during 60s background Run A!"
      s6a_a_ok=0
    fi
  done
  adb 60 shell am start -W -n "$appId/.MainActivity" | tr -d '\r'
  local cur_pid_after_a
  cur_pid_after_a=$(app_pid || true)
  echo "resumed Run A: pid=${cur_pid_after_a:-(none)} (expected $pid_a)"
  [ "$cur_pid_after_a" = "$pid_a" ] || s6a_a_ok=0
  send_cmd step "step 6a-A resume storage" storage-verify-1m "$persist_cid" 60 || s6a_a_ok=0
  send_cmd step "step 6a-A clear heard" delivery-clear "" 30 || s6a_a_ok=0
  start_host_sender "m27-resume-b2a-"
  send_cmd step "step 6a-A resume host->app" delivery-wait "/lcn/m27/b2a/proto 90 m27-resume-b2a-" 120 || s6a_a_ok=0
  stop_host_sender
  send_app_to_host_and_verify "step 6a-A resume" "m27-resume-a2b-" || s6a_a_ok=0
  if [ "$s6a_a_ok" = 1 ]; then
    echo "STEP_6A_RUN_A_PASS"
  else
    echo "STEP_6A_RUN_A_FAIL"
    failures=$((failures + 1))
  fi

  echo ""
  echo "== STEP 6a-B [F3]: 60 s Background with host desktop logosd STOPPED mid-background"
  local s6a_b_ok=1
  adb 20 shell input keyevent KEYCODE_HOME
  sleep 15
  echo "stopping host desktop logosd at t=15s into background [F3]..."
  stop_peer
  for t in 35 60; do
    if [ "$t" = 35 ]; then sleep 20; else sleep 25; fi
    local cur_pid_b
    cur_pid_b=$(app_pid || true)
    echo "background Run B [F3] t=${t}s: pid=${cur_pid_b:-(none)} (expected $pid_a)"
    if [ "$cur_pid_b" != "$pid_a" ]; then
      echo "ERROR: process crashed during [F3] host-stop background!"
      s6a_b_ok=0
    fi
  done
  adb 60 shell am start -W -n "$appId/.MainActivity" | tr -d '\r'
  local cur_pid_after_b
  cur_pid_after_b=$(app_pid || true)
  echo "resumed Run B [F3]: pid=${cur_pid_after_b:-(none)} (expected $pid_a)"
  [ "$cur_pid_after_b" = "$pid_a" ] || s6a_b_ok=0
  send_cmd step "step 6a-B [F3] resume storage" storage-verify-1m "$persist_cid" 60 || s6a_b_ok=0
  send_cmd shutdown "step 6a-B clean shutdown" "" "" 30 || s6a_b_ok=0
  wait_process_exit "$pid_a" 30 || { echo "ERROR: pid $pid_a did not exit after shutdown"; s6a_b_ok=0; }
  dump_demo_log "Steps 1-6a full run"
  if adb 20 shell "run-as $appId grep -q 'DEMO_CLEAN_SHUTDOWN exit=0' files/logs/demo.log" 2>/dev/null; then
    echo "Run A+B clean shutdown marker verified: DEMO_CLEAN_SHUTDOWN exit=0"
  else
    echo "ERROR: missing DEMO_CLEAN_SHUTDOWN exit=0 in files/logs/demo.log"
    s6a_b_ok=0
  fi
  if [ "$s6a_b_ok" = 1 ]; then
    echo "STEP_6A_RUN_B_F3_PASS"
  else
    echo "STEP_6A_RUN_B_F3_FAIL"
    failures=$((failures + 1))
  fi

  echo ""
  echo "== STEP 6b: 10x Clean Shutdown (_exit(0), 0 crashes / tombstones / FATAL EXCEPTION)"
  local clean_pass=0
  adb 20 logcat -c >/dev/null 2>&1 || true
  for iter in $(seq 1 10); do
    local iter_ok=1
    adb 20 shell "run-as $appId sh -c 'rm -f files/logs/demo.log files/logs/runtime-stderr.log'" >/dev/null 2>&1 || true
    if ! launch_and_wait_started 120; then
      iter_ok=0
    else
      local p=$LAST_PID
      send_cmd shutdown "clean-$iter" "" "" 30 || iter_ok=0
      if ! wait_process_exit "$p" 30; then
        echo "clean-$iter: ERROR process $p did not exit"
        iter_ok=0
      fi
      sleep 2
      local after_p
      after_p=$(app_pid || true)
      if [ -n "$after_p" ]; then
        echo "clean-$iter: ERROR process unexpectedly running (pid=$after_p) after _exit(0)"
        iter_ok=0
      fi
      if ! adb 20 shell "run-as $appId grep -q 'DEMO_CLEAN_SHUTDOWN exit=0' files/logs/demo.log" 2>/dev/null; then
        echo "clean-$iter: ERROR missing DEMO_CLEAN_SHUTDOWN exit=0"
        dump_demo_log "clean-$iter FAILED"
        iter_ok=0
      fi
      local crashes
      crashes=$(adb 30 logcat -d | tr -d '\r' | grep -E "FATAL EXCEPTION|Fatal signal|SIGABRT|SIGSEGV|tombstone" | grep -E "$appId|M27Demo|liblogos|libdemo_jni|FATAL EXCEPTION|Fatal signal|SIGABRT|SIGSEGV" || true)
      if [ -n "$crashes" ]; then
        echo "clean-$iter: ERROR crash lines in logcat:"
        printf '%s\n' "$crashes" | head -20 | sed 's/^/  /'
        iter_ok=0
      fi
      adb 20 logcat -c >/dev/null 2>&1 || true
    fi
    if [ "$iter_ok" = 1 ]; then
      clean_pass=$((clean_pass + 1))
      echo "clean-shutdown $iter/10: PASS (pid=$LAST_PID, DEMO_CLEAN_SHUTDOWN exit=0, 0 crashes)"
    else
      echo "clean-shutdown $iter/10: FAIL"
    fi
  done
  echo "STEP_6B_CLEAN_SHUTDOWN: $clean_pass/10"
  if [ "$clean_pass" = 10 ]; then
    echo "STEP_6B_PASS"
  else
    echo "STEP_6B_FAIL"
    failures=$((failures + 1))
  fi

  echo ""
  echo "== STEP 6c: 10x Kill Test [F2] (restart host logosd -> launch -> put 1MiB + delivery -> am force-stop -> relaunch -> verify 1MiB)"
  start_peer "step-6c-kill-test" || { failures=$((failures + 1)); return 1; }
  pack_and_install_apk "step-6c-kill-test"
  local kill_pass=0
  for iter in $(seq 1 10); do
    local k_ok=1
    adb 20 shell "run-as $appId sh -c 'rm -f files/logs/demo.log files/logs/runtime-stderr.log'" >/dev/null 2>&1 || true
    if ! launch_and_wait_started 120; then
      k_ok=0
    else
      local p1=$LAST_PID
      send_cmd step "kill-$iter put" storage-put-1m "$persist_cid" 90 || k_ok=0
      send_cmd step "kill-$iter delivery" delivery-info "" 60 || k_ok=0
      echo "kill-$iter: sending am force-stop $appId (SIGKILL to pid=$p1)"
      adb 30 shell am force-stop "$appId"
      wait_process_exit "$p1" 20 || { echo "kill-$iter: ERROR pid $p1 still alive after force-stop"; k_ok=0; }
      sleep 1
      adb 20 shell "run-as $appId sh -c 'rm -f files/logs/demo.log files/logs/runtime-stderr.log'" >/dev/null 2>&1 || true
      if ! launch_and_wait_started 120; then
        echo "kill-$iter: ERROR relaunch after force-stop failed"
        dump_demo_log "kill-$iter relaunch FAILED"
        adb 30 shell am force-stop "$appId" || true
        k_ok=0
      else
        local p2=$LAST_PID
        send_cmd step "kill-$iter verify" storage-verify-1m "$persist_cid" 90 || k_ok=0
        send_cmd shutdown "kill-$iter shutdown" "" "" 30 || k_ok=0
        wait_process_exit "$p2" 30 || k_ok=0
        if ! adb 20 shell "run-as $appId grep -q 'DEMO_CLEAN_SHUTDOWN exit=0' files/logs/demo.log" 2>/dev/null; then
          echo "kill-$iter: ERROR missing clean shutdown after verify"
          k_ok=0
        fi
      fi
    fi
    if [ "$k_ok" = 1 ]; then
      kill_pass=$((kill_pass + 1))
      echo "kill-test $iter/10: PASS (put + delivery -> SIGKILL -> relaunch all 5 running -> verify 1MiB)"
    else
      echo "kill-test $iter/10: FAIL"
    fi
  done
  echo "STEP_6C_KILL_TEST: $kill_pass/10"
  if [ "$kill_pass" = 10 ]; then
    echo "STEP_6C_PASS"
  else
    echo "STEP_6C_FAIL"
    failures=$((failures + 1))
  fi

  echo ""
  echo "================================================================"
  echo "== SUMMARY (failures=$failures)"
  echo "================================================================"
  if [ "$failures" = 0 ]; then
    echo "DEMO_ANDROID_OK"
  else
    echo "DEMO_ANDROID_FAILED (failures=$failures)"
    return 1
  fi
}

run_all 2>&1 | tee "$out/transcript.txt"
grep -q '^DEMO_ANDROID_OK$' "$out/transcript.txt"
