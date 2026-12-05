# The body of `nix run .#spike-android` (nix/spike-android.nix sets sdk, spike, appId and
# systemImage). Boots a headless x86_64 emulator the way logos-sdk-common's test-android does
# (its own adb server, its own AVD; needs /dev/kvm), then:
#
# 1. as a plain program under adb shell, in /data/local/tmp/lcn-m22: spike_unix_probe, then
#    spike_mobile_host;
# 2. as the app m22-spike.apk installs, through `run-as` (the app's user, the runas_app domain,
#    its own files directory), the programs from its native-library directory: spike_unix_probe
#    in the files directory, then spike_mobile_host;
# 3. in the app's own process, the one the zygote starts for its activity (untrusted_app), after
#    `pm clear`, so the framework makes the app's files directory afresh (its mode is shown).
#    Two launches, one Runtime each (G925): spike_module's route to meter_module over local
#    transport, with the endpoint base the Runtime makes (files/t/work/endpoints), then with the
#    files directory itself as the base, to show what the base check answers. Each time
#    libspike_app.so's thread runs the probe, then the host, and the endpoint directory and
#    socket are listed with their modes;
# 4. under a real policy (the Capability Authority, authority.cbor), as a plain program under
#    adb shell.
#
# Writes DIR/transcript.txt (default build/spike-android) and stops the emulator. Exits 0 when
# spike_mobile_host passed under adb shell, through run-as, over local transport in the app's
# process and under the policy; the probes' results and the files-directory base's answer are
# evidence either way.
#
# Usage: spike-android [DIR]

out=${1:-build/spike-android}
mkdir -p "$out"
out=$(cd "$out" && pwd)
if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
  echo "spike-android: /dev/kvm is not usable by $(id -un)" >&2
  exit 1
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/lcn-spike-android-XXXXXX")
export ANDROID_SDK_ROOT="$sdk/libexec/android-sdk"
export ANDROID_HOME="$ANDROID_SDK_ROOT"
export ANDROID_USER_HOME="$work/user"
export ANDROID_AVD_HOME="$work/avd"
mkdir "$ANDROID_USER_HOME" "$ANDROID_AVD_HOME"

# As test-android: a program with none of this shell's descriptors but the standard three, so an
# adb server or an emulator that outlives its command holds no lock of the caller's.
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
adb_in() { # adb_in SECONDS ARG... < FILE
  (bare timeout --foreground -k 10 "$1" "$ANDROID_SDK_ROOT/platform-tools/adb" "${@:2}")
}
unused() { # unused PORT: nothing listens there
  ! (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null
}

export ADB_LOCAL_TRANSPORT_MAX_PORT=5554
for port in $(shuf -i 20000-29999 -n 20); do
  if unused "$port"; then
    export ANDROID_ADB_SERVER_PORT="$port"
    break
  fi
done

emulator=""
stop() {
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
trap stop EXIT

adb 60 start-server >"$work/adb.log" 2>&1 || {
  cat "$work/adb.log" >&2
  exit 1
}

for half in $(shuf -i 2793-2840); do
  port=$((2 * half))
  if unused "$port" && unused "$((port + 1))"; then
    break
  fi
done
export ANDROID_SERIAL="emulator-$port"
echo no | "$sdk/bin/avdmanager" create avd --force -n lcn-m22 -k "$systemImage" \
  -p "$ANDROID_AVD_HOME/lcn-m22.avd" >/dev/null
echo "spike-android: booting $systemImage on $ANDROID_SERIAL" >&2
bare "$ANDROID_SDK_ROOT/emulator/emulator" -avd lcn-m22 -port "$port" -memory 4096 -no-window \
  -no-audio -no-boot-anim -no-snapshot -gpu swiftshader_indirect -accel on \
  </dev/null >"$work/emulator.log" 2>&1 &
emulator=$!
end=$((SECONDS + 300))
until [ "$(adb 20 shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; do
  if ! kill -0 "$emulator" 2>/dev/null || [ "$SECONDS" -gt "$end" ]; then
    echo "spike-android: $ANDROID_SERIAL did not boot; the end of its log:" >&2
    tail -20 "$work/emulator.log" >&2
    exit 1
  fi
  sleep 2
done
echo "spike-android: booted" >&2

dest=/data/local/tmp/lcn-m22
# Runs a command on the device and prints its exit status as the last line.
on_device() { # on_device SECONDS COMMAND
  adb "$1" shell "$2; echo LCN_EXIT=\$?" 2>&1 | tr -d '\r'
}
status_of() { sed -n 's/^LCN_EXIT=\([0-9]*\)$/\1/p' | tail -1; }
# One launch of the activity, one run (spike_native_activity.c): the configuration goes in through
# run-as, then FILES/go names the run; its output is FILES/NAME.txt, and FILES/NAME.done ends it.
activity_run() { # activity_run NAME CONFIG DIR BASE: DIR the run's directory under files
  local name=$1 config=$2 dir=$3 base=$4 done_line
  echo "-- the activity, run $name ($config, endpoint base $base)"
  adb 20 logcat -c >/dev/null 2>&1 || true
  { adb 60 shell am start -W -n "$appId/android.app.NativeActivity" || true; } | tr -d '\r'
  echo "the files directory now (one stat):"
  on_device 30 "run-as $appId sh -c 'stat -c \"%A %a %U %G %n\" files; ls -ldZ files'"
  to_app "$spike/$config" "$config"
  on_device 30 "run-as $appId sh -c 'umask 077; rm -rf files/$dir; mkdir files/$dir'"
  on_device 30 "run-as $appId sh -c 'printf \"$name\\n$config\\n$base\\n\" > files/go.tmp && mv files/go.tmp files/go'"
  end=$((SECONDS + 600))
  while [ "$SECONDS" -lt "$end" ] && ! adb 20 shell run-as "$appId" cat "files/$name.done" >/dev/null 2>&1; do
    sleep 2
  done
  echo "the app's processes (user, pid, SELinux context):"
  adb 20 shell ps -A -o USER,PID,LABEL,NAME | tr -d '\r' | grep -E "LABEL|$appId" || true
  { adb 20 shell run-as "$appId" cat "files/$name.txt" 2>&1 || true; } | tr -d '\r' | tee "$work/$name.txt"
  done_line=$({ adb 20 shell run-as "$appId" cat "files/$name.done" 2>/dev/null || true; } | tr -d '\r')
  echo "files/$name.done: ${done_line:-(none)}"
  if [ -z "$done_line" ]; then
    echo "the activity did not finish; the log's lines about it:"
    adb 30 logcat -d | tr -d '\r' | grep -E "$appId|NativeActivity|DEBUG|libspike_app" | tail -60 || true
  fi
  adb 20 shell am force-stop "$appId" || true
}
# Copies FILE into the app's files directory as NAME through run-as, and checks it arrived whole.
# The device shell gets one string, so the redirection is run-as's shell's, in the app's directory.
to_app() { # to_app FILE NAME
  local want got
  adb_in 60 shell -T "run-as $appId sh -c 'cat > files/$2'" <"$1"
  want=$(sha256sum <"$1" | cut -d' ' -f1)
  got=$({ adb 20 shell "run-as $appId sha256sum files/$2" || true; } | tr -d '\r' | cut -d' ' -f1)
  if [ "$got" = "$want" ]; then
    echo "files/$2: sha256 $got, as built"
  else
    echo "files/$2: sha256 '$got', not $want as built"
    return 1
  fi
}

run() {
  echo "== the device"
  echo "Android $(adb 20 shell getprop ro.build.version.release | tr -d '\r'), API $(adb 20 shell getprop ro.build.version.sdk | tr -d '\r'), ABI $(adb 20 shell getprop ro.product.cpu.abi | tr -d '\r'), SELinux $(adb 20 shell getenforce | tr -d '\r')"
  adb 20 shell uname -a | tr -d '\r'

  echo "== 1. a plain program under adb shell, in $dest"
  adb 60 shell mkdir -p "$dest/run"
  adb 300 push "$spike/lib/." "$spike/bin/." "$spike/shell.cbor" "$spike/authority.cbor" "$dest/" \
    >/dev/null
  adb 60 shell chmod 755 "$dest/spike_mobile_host" "$dest/spike_unix_probe"
  echo "-- spike_unix_probe $dest"
  on_device 120 "cd $dest && ./spike_unix_probe $dest" | tee "$work/shell-probe.txt"
  echo "-- spike_mobile_host shell.cbor"
  on_device 600 "cd $dest && ./spike_mobile_host shell.cbor" | tee "$work/shell-host.txt"

  echo "== 2. the app $appId: its user, its SELinux domain, its own files directory"
  adb 300 install -r -t "$spike/m22-spike.apk" | tr -d '\r'
  apk=$(adb 20 shell pm path "$appId" | tr -d '\r' | sed -n 's/^package://p')
  libdir=$(dirname "$apk")/lib/x86_64
  echo "the package: $apk; its native libraries: $libdir"
  adb 20 shell ls -lZ "$libdir" | tr -d '\r'
  on_device 60 "run-as $appId sh -c 'mkdir -p files/run && cd files && pwd && id && ls -ldZ .'"
  echo "-- spike_unix_probe in the app's files directory"
  on_device 120 "run-as $appId sh -c 'cd files && $libdir/libspike_unix_probe.so \$PWD'" |
    tee "$work/app-probe.txt"
  echo "-- spike_mobile_host app.cbor, as the app"
  to_app "$spike/app.cbor" app.cbor
  on_device 600 "run-as $appId sh -c 'cd files && $libdir/libspike_mobile_host.so app.cbor'" |
    tee "$work/app-host.txt"

  echo "== 3. the app's own process (its activity, android.app.NativeActivity + libspike_app.so)"
  files=/data/user/0/$appId/files
  echo "pm clear: the framework makes the app's data directories afresh at the next launch"
  adb 60 shell pm clear "$appId" | tr -d '\r'
  adb 20 shell input keyevent KEYCODE_WAKEUP >/dev/null 2>&1 || true
  adb 20 shell wm dismiss-keyguard >/dev/null 2>&1 || true
  activity_run transport transport.cbor t "$files/t/work/endpoints"
  activity_run files-base files-base.cbor f "$files"

  echo "== 4. a real policy: the Capability Authority decides (a plain program under adb shell)"
  on_device 600 "cd $dest && mkdir -p ca && ./spike_mobile_host authority.cbor --authority ca" |
    tee "$work/authority-host.txt"

  echo "== summary"
  echo "unix-stream probe under adb shell ($dest): exit $(status_of <"$work/shell-probe.txt")"
  echo "unix-stream probe as the app (its files directory): exit $(status_of <"$work/app-probe.txt")"
  echo "spike_mobile_host under adb shell: exit $(status_of <"$work/shell-host.txt")"
  echo "spike_mobile_host as the app: exit $(status_of <"$work/app-host.txt")"
  exit_in() { sed -n "s/^$1=\\([0-9]*\\)\$/\\1/p" "$work/$2.txt" | tail -1; }
  activity_probe=$(exit_in LCN_PROBE_EXIT transport)
  transport_host=$(exit_in LCN_HOST_EXIT transport)
  files_host=$(exit_in LCN_HOST_EXIT files-base)
  echo "unix-stream probe in the app's own process: exit ${activity_probe:-(none)}"
  echo "spike_mobile_host in the app's own process, meter over local transport: exit ${transport_host:-(none)}"
  grep -E '^  .*(socket|directory), mode' "$work/transport.txt" | sed 's/^/  /' || true
  echo "the same with the files directory as the endpoint base: exit ${files_host:-(none)}; the Runtime's answer:"
  grep -E 'FAILED|endpoint' "$work/files-base.txt" | grep -vE '^endpoints|^  /' | head -3 | sed 's/^/  /' || true
  echo "spike_mobile_host under the Capability Authority (adb shell): exit $(status_of <"$work/authority-host.txt")"
  if [ "$(status_of <"$work/shell-host.txt")" = 0 ] && [ "$(status_of <"$work/app-host.txt")" = 0 ] &&
    [ "$transport_host" = 0 ] && [ "$(status_of <"$work/authority-host.txt")" = 0 ]; then
    echo "SPIKE_ANDROID_OK"
  fi
}
run 2>&1 | tee "$out/transcript.txt"
grep -q '^SPIKE_ANDROID_OK$' "$out/transcript.txt"
