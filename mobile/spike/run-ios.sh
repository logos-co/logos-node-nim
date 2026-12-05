# The body of `nix run .#build-ios-spike` (nix/spike-ios.nix sets kit, buildRuntime, buildMeter,
# buildTemplate, meterCddl, greeterCddl and refuse). Needs Xcode with an iOS simulator runtime.
#
# 1. Each library by its own SDK's iOS build: LogosRuntime.framework (core), libmeter_module
#    (the Rust SDK), libgreeter_module (the C++ SDK's template, exceptions on).
# 2. spike_module (`-d:spikeMobile`) for the arm64 simulator with Xcode's clang, and its audit.
# 3. spike_mobile_host, linked with the four; no dlopen, no dlsym.
# 4. Isolation (G106): each library's exports against its list, its undefined symbols against
#    the others' exports, what it links.
# 5. A simulator of its own from the newest iOS runtime installed; the host runs in it
#    (`simctl spawn`) twice: under allow-all (app.cbor), then under a real policy, the Capability
#    Authority that liblogos_runtime links (authority.cbor, `--authority ca`); the simulator is
#    deleted.
#
# Usage: build-ios-spike [DIR]   writes DIR/transcript.txt, the libraries and the host under DIR/app
#                                (default build/spike-ios). Exits 0 when the host passed both times.

out=${1:-build/spike-ios}
mkdir -p "$out"
out=$(cd "$out" && pwd)
minIos=15.0 # [IMPL] the oldest iOS the binaries target, as core's frameworks and test-ios
target=arm64-apple-ios$minIos-simulator

# Xcode's tools only, the Xcode xcode-select names (as the SDKs' iOS builds).
unset DEVELOPER_DIR SDKROOT MACOSX_DEPLOYMENT_TARGET
xcrun=/usr/bin/xcrun
if ! simSdk=$("$xcrun" --sdk iphonesimulator --show-sdk-path 2>/dev/null) ||
  ! clang=$("$xcrun" --sdk iphonesimulator -f clang 2>/dev/null); then
  echo "build-ios-spike: no iOS SDK; install Xcode and select it with xcode-select" >&2
  exit 1
fi
toolchain=$(dirname "$clang")
export PATH="$toolchain:$PATH"
export CC="$toolchain/clang" CXX="$toolchain/clang++"
nm_() { "$xcrun" nm "$@"; }

work=$(mktemp -d "${TMPDIR:-/tmp}/lcn-ios-spike-XXXXXX")
# `run` runs in the tee pipeline below, a subshell, so the simulator it creates is known here
# only through $work/udid.
cleanup() {
  local udid=""
  [ ! -s "$work/udid" ] || udid=$(cat "$work/udid")
  if [ -n "$udid" ]; then
    "$xcrun" simctl shutdown "$udid" >/dev/null 2>&1 || true
    "$xcrun" simctl delete "$udid" >/dev/null 2>&1 || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT

run() {
  echo "== 1. the libraries, each by its own SDK's iOS build"
  echo "-- core: build-ios-runtime"
  "$buildRuntime" "$out/runtime"
  echo "-- the Rust SDK: build-ios-meter-module"
  "$buildMeter" "$out/meter"
  echo "-- the C++ SDK: build-ios-template"
  "$buildTemplate" "$out/template"

  echo "== 2. spike_module for the arm64 simulator (-d:spikeMobile)"
  cp -R "$kit/src" "$work/src"
  chmod -R u+w "$work/src"
  local paths=()
  while read -r p; do paths+=("$p"); done < <(sed -n 's/^--path:"\(.*\)"$/--path:\1/p' "$work/src/nimble.paths")
  app=$out/app
  rm -rf "$app"
  mkdir -p "$app"
  (cd "$work/src" && nim c --hints:off --mm:orc -d:release --noNimblePath "${paths[@]}" \
    -d:noSignalHandler --import:logos_sdk_common/base/hostsignals \
    -d:spikeMobile -d:spikeMeterCddl="$meterCddl" -d:spikeGreeterCddl="$greeterCddl" \
    --os:ios --cpu:arm64 --cc:clang --nimcache:"$work/nc" \
    --passC:"-target $target -isysroot $simSdk" --passL:"-target $target -isysroot $simSdk" \
    --passL:-Wl,-install_name,@rpath/liblogos_spike_module.dylib \
    --passL:-Wl,-exported_symbols_list,link/link.exports \
    --app:lib --nimMainPrefix:liblogos_spike_module \
    -o:"$app/liblogos_spike_module.dylib" spike_module.nim </dev/null)
  echo "the audit of a library for a phone (G910):"
  # Nim's random bytes come from the Security framework (as core's frameworks).
  mobile-audit --platform ios-simulator "${refuse[@]}" --exports "$work/src/link/link.exports" \
    --allow-needed /System/Library/Frameworks/Security.framework/Security \
    "$app/liblogos_spike_module.dylib"

  echo "== 3. the host"
  cp -R "$out/runtime/iphonesimulator/LogosRuntime.framework" "$app/"
  cp "$out/meter/aarch64-apple-ios-sim/libmeter_module.dylib" \
    "$out/template/iphonesimulator-exc/libgreeter_module.dylib" "$app/"
  cp "$kit"/c/* "$work/"
  "$CC" -target "$target" -isysroot "$simSdk" -std=c11 -Wall -Werror -I "$kit/gen" \
    -o "$app/spike_mobile_host" "$work/spike_mobile_host.c" "$kit"/gen/*_static.c \
    -F "$app" -framework LogosRuntime -L "$app" -llogos_spike_module -lmeter_module \
    -lgreeter_module -Wl,-rpath,@executable_path
  echo "install names:"
  for l in "$app/LogosRuntime.framework/LogosRuntime" "$app"/*.dylib; do
    echo "  $(basename "$l"): $(otool -D "$l" | tail -1)"
  done
  echo "the host links:"
  otool -L "$app/spike_mobile_host" | tail -n +2 | sed 's/^\t*/  /'
  echo "the host's undefined symbols that load or look up code (none expected):"
  if nm_ -u "$app/spike_mobile_host" | grep -wE '_dlopen|_dlsym|_dlvsym'; then return 1; fi
  echo "  none"

  echo "== 4. isolation (G106): each library's exports and undefined symbols"
  local isolation=1 m l list others clash
  declare -A libof=(
    [runtime]="$app/LogosRuntime.framework/LogosRuntime"
    [spike_module]="$app/liblogos_spike_module.dylib"
    [meter_module]="$app/libmeter_module.dylib"
    [greeter_module]="$app/libgreeter_module.dylib"
  )
  declare -A listof=(
    [runtime]="$kit/lists/runtime.exports"
    [spike_module]="$work/src/link/link.exports"
    [meter_module]="$kit/lists/meter_module.exports"
    [greeter_module]="$kit/lists/greeter_module.exp"
  )
  local names="runtime spike_module meter_module greeter_module"
  mkdir -p "$out/isolation"
  for m in $names; do
    nm_ -gU "${libof[$m]}" | awk '{print $3}' | sort -u >"$out/isolation/exports-$m"
    nm_ -u "${libof[$m]}" | sort -u >"$out/isolation/undefined-$m"
  done
  for m in $names; do
    l=${libof[$m]}
    list=$(grep -E '^_[A-Za-z0-9_]+$' "${listof[$m]}" | sort -u)
    echo "-- $m ($l)"
    echo "   exports ($(wc -l <"$out/isolation/exports-$m")): $(tr '\n' ' ' <"$out/isolation/exports-$m" | cut -c1-600)"
    if [ "$(cat "$out/isolation/exports-$m")" = "$list" ]; then
      echo "   exports = its list ($(printf '%s\n' "$list" | wc -l) names): yes"
    else
      echo "   exports = its list: NO"
      diff <(printf '%s\n' "$list") "$out/isolation/exports-$m" | sed 's/^/     /' | head -20 || true
      isolation=0
    fi
    echo "   links: $(otool -L "$l" | tail -n +2 | awk '{print $1}' | tr '\n' ' ')"
    others=$(for o in $names; do [ "$o" = "$m" ] || cat "$out/isolation/exports-$o"; done | sort -u)
    clash=$(comm -12 "$out/isolation/undefined-$m" <(printf '%s\n' "$others") | tr '\n' ' ')
    echo "   undefined: $(wc -l <"$out/isolation/undefined-$m"); of them defined by another library here: ${clash:-none}"
    [ -z "$clash" ] || isolation=0
  done
  echo "the undefined symbols of each library (all the platform's):"
  for m in $names; do
    echo "-- $m: $(tr '\n' ' ' <"$out/isolation/undefined-$m" | cut -c1-4000)"
  done
  if [ "$isolation" = 1 ]; then echo "ISOLATION_OK"; else echo "ISOLATION_FAILED"; fi

  echo "== 5. the simulator"
  local runtimes runtime device udid status=0 authority=0
  runtimes=$("$xcrun" simctl list runtimes -j)
  runtime=$(jq -r '[.runtimes[] | select(.isAvailable and (.identifier | test("SimRuntime\\.iOS-[0-9]+-[0-9]+$")))]
    | sort_by(.version | split(".") | map(tonumber)) | last | .identifier // empty' <<<"$runtimes")
  if [ -z "$runtime" ]; then
    echo "build-ios-spike: no iOS simulator runtime; run: xcodebuild -downloadPlatform iOS"
    return 1
  fi
  device=$(jq -r --arg r "$runtime" '.runtimes[] | select(.identifier == $r)
    | [.supportedDeviceTypes[] | select(.productFamily == "iPhone")] | first | .identifier // empty' <<<"$runtimes")
  udid=$("$xcrun" simctl create "lcn-m22-spike-$$" "$device" "$runtime")
  echo "$udid" >"$work/udid"
  echo "booting $device on $runtime ($udid)"
  "$xcrun" simctl boot "$udid"
  if ! timeout 300 "$xcrun" simctl bootstatus "$udid" -b >/dev/null; then
    echo "the simulator did not report booted within 300 s; running anyway"
  fi
  echo "contract roots: meter_module $(cat "$kit/roots/meter_module.hex"), greeter_module $(cat "$kit/roots/greeter_module.hex")"
  python3 "$work/mobile_config.py" "$app/app.cbor" "$out/run" \
    "$(cat "$kit/commitments/meter_module.hex")" "$(cat "$kit/commitments/greeter_module.hex")"
  python3 "$work/mobile_config.py" "$app/authority.cbor" "$out/ca" \
    "$(cat "$kit/commitments/meter_module.hex")" "$(cat "$kit/commitments/greeter_module.hex")" --authority
  rm -rf "$out/run" "$out/ca"
  mkdir -p "$out/run" "$out/ca"
  echo "-- spike_mobile_host app.cbor, in the simulator (policy allow-all)"
  "$xcrun" simctl spawn "$udid" "$app/spike_mobile_host" "$app/app.cbor" </dev/null || status=$?
  echo "spike_mobile_host exit $status"
  echo "-- spike_mobile_host authority.cbor --authority ca, in the simulator (the Capability Authority decides)"
  "$xcrun" simctl spawn "$udid" "$app/spike_mobile_host" "$app/authority.cbor" --authority ca </dev/null ||
    authority=$?
  echo "spike_mobile_host under the Capability Authority: exit $authority"
  if [ "$status" = 0 ] && [ "$authority" = 0 ] && [ "$isolation" = 1 ]; then echo "SPIKE_IOS_OK"; fi
}
run 2>&1 | tee "$out/transcript.txt"
grep -q '^SPIKE_IOS_OK$' "$out/transcript.txt"
