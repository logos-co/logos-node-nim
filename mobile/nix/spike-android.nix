# M2.2 on the Android emulator (mobile plan §5; README.md), x86_64 Linux only.
#
# - `spike-android-x86_64`: spike_module built with the NDK (`-d:spikeMobile`, API 33, as core's,
#   the Rust SDK's and the C++ SDK's Android libraries), the tables `lcn-common static-table` writes
#   from each library's linker list, spike_mobile_host and spike_unix_probe built with the NDK's
#   clang, the same two as one library for the app's own process (libspike_app.so, with
#   spike_native_activity.c), the isolation evidence (G106: llvm-nm and llvm-readelf, as on a
#   desktop), the app-configs, and `m22-spike.apk`: a package with no code of its own,
#   debuggable, whose one activity is the platform's NativeActivity loading libspike_app.so, and
#   whose native-library directory holds the libraries and the two programs (named lib*.so, so
#   the installer extracts them). With it the programs run as the app's user in its SELinux
#   domain for `run-as`, and libspike_app.so runs in the app's own process (untrusted_app), each
#   in the app's own files directory.
# - the app `spike-android [DIR]`: boots an emulator as logos-sdk-common's test-android does (its
#   SDK, API 35, x86_64, its own adb server; needs /dev/kvm), runs the probe and the host as a plain
#   program under adb shell in /data/local/tmp, through run-as in the app's files directory, and
#   in the app's own process (the activity), writes the transcript to DIR (default
#   build/spike-android), and stops the emulator.
#
# The Android SDK and NDK are logos-sdk-common's `android-sdk` and `android-ndk` (DECISIONS I46,
# G915), nothing else.
{
  pkgs,
  lib,
  i,
  common,
  lcnCommon,
  nimDerivation,
  spikeMobileSrc,
  spikeLib,
  meterCddl,
  greeterCddl,
  ...
}:
let
  system = "x86_64-linux";
  cp = common.packages.${system};
  androidSdk = cp.android-sdk;
  androidNdk = cp.android-ndk;
  mobileAudit = cp.mobile-audit;
  runtime = i.logos-core-nim.packages.${system}.logos-runtime-android-x86_64;
  meter = i.logos-sdk-rust.packages.${system}.meter-module-android-x86_64;
  rustRendered = i.logos-sdk-rust.packages.${system}.rendered;
  greeter = i.logos-sdk-cpp.packages.${system}.template-android-x86_64;
  logosSdkCpp = i.logos-sdk-cpp.packages.${system}.logos-sdk-cpp;

  minApi = "33";
  triple = "x86_64-linux-android";
  target = "--target=${triple}${minApi}";
  ndkLlvm = "${androidNdk}/libexec/android-sdk/ndk-bundle/toolchains/llvm/prebuilt/linux-x86_64";
  ndkBin = "${ndkLlvm}/bin";
  platformLibs = "${ndkLlvm}/sysroot/usr/lib/${triple}/${minApi}";
  sdkRoot = "${androidSdk}/libexec/android-sdk";
  appId = "co.logos.m22spike";

  # What a library on a phone must not call (G900's list, as core's and the SDKs' audits use it).
  refuse = lib.escapeShellArgs (
    map (s: "--refuse=${s}") [
      "dlopen"
      "android_dlopen_ext"
      "dlsym"
      "dlvsym"
      "posix_spawn*"
      "fork"
      "vfork"
      "exec*"
      "fexecve"
      "system"
      "popen"
    ]
  );

  spikeAndroid = nimDerivation {
    pname = "lcn-mobile-spike-android-x86_64";
    version = "0.1.0";
    src = spikeMobileSrc;
    nativeBuildInputs = [
      lcnCommon
      logosSdkCpp
      pkgs.python3
      pkgs.zip
      pkgs.openssl
      pkgs.jdk
    ];
    buildPhase = ''
      runHook preBuild
      set -o pipefail
      export CC=${ndkBin}/clang CXX=${ndkBin}/clang++
      paths=$(sed -n 's/^--path:"\(.*\)"$/--path:\1/p' nimble.paths)
      mkdir -p build/lib build/bin build/app build/gen build/lists
      main() {
      echo "== spike_module for Android x86_64 (API ${minApi}), -d:spikeMobile"
      nim c --hints:off --mm:orc -d:release --noNimblePath $paths \
        -d:noSignalHandler --import:logos_sdk_common/base/hostsignals \
        -d:spikeMobile -d:spikeMeterCddl=${meterCddl} -d:spikeGreeterCddl=${greeterCddl} \
        --os:android --cpu:amd64 --cc:clang --passC:${target} --passL:${target} \
        --passL:-Wl,-soname,liblogos_spike_module.so --passL:-Wl,-z,max-page-size=16384 \
        --passL:-Wl,--version-script=link/link.map \
        --app:lib --nimMainPrefix:liblogos_spike_module --nimcache:$TMPDIR/nc-spike \
        -o:build/lib/liblogos_spike_module.so spike_module.nim
      ${ndkBin}/llvm-strip --strip-unneeded build/lib/liblogos_spike_module.so
      echo "the audit of a library for a phone (G910):"
      ${lib.getExe mobileAudit} --platform android-x86_64 --platform-libs ${platformLibs} ${refuse} \
        --exports link/link.exports build/lib/liblogos_spike_module.so

      echo "== the libraries"
      cp ${runtime}/lib/liblogos_runtime.so ${meter}/lib/libmeter_module.so \
        ${greeter}/lib/libgreeter_module.so build/lib/
      chmod u+w build/lib/*.so
      ls -l build/lib

      echo "== the lists each library links with"
      cp gen/spike_module_kit.map build/lists/spike_module.map
      cp ${rustRendered}/goldens/meter_module/meter_module.map build/lists/meter_module.map
      # The C++ list as the template's build renders it (lcn-node's M2.1 check does the same).
      lcn-common describe --out:cppgen ${greeterCddl}
      logos-cpp-gen render cppgen/greeter_module.lcnbd --out:cppgen
      cp cppgen/greeter_module.map build/lists/greeter_module.map
      { echo "{ global:"; sed -nE 's/^logos_result_t (logos_runtime_[a-z_]+)\(.*/  \1;/p' \
          ${runtime}/include/logos_runtime.h | sort -u; echo "local: *; };"; } > build/lists/runtime.map

      echo "== lcn-common static-table"
      for m in spike_module meter_module greeter_module; do
        lcn-common static-table --out:build/gen --module:$m build/lists/$m.map
      done
      cp ${runtime}/include/logos_runtime.h ${runtime}/include/logos_types.h build/gen/
      ls build/gen

      echo "== the programs (the NDK's clang, a PIE each)"
      cp ${../spike/spike_mobile_host.c} spike_mobile_host.c
      cp ${../spike/spike_probe.h} spike_probe.h
      cp ${../spike/spike_unix_probe.c} spike_unix_probe.c
      cp ${../spike/spike_native_activity.c} spike_native_activity.c
      ${ndkBin}/clang ${target} -std=c11 -Wall -Werror -fPIE -pie -I build/gen \
        -o build/bin/spike_mobile_host spike_mobile_host.c build/gen/*_static.c \
        -L build/lib -llogos_runtime -llogos_spike_module -lmeter_module -lgreeter_module \
        -Wl,-rpath,'$ORIGIN' -Wl,-z,max-page-size=16384
      ${ndkBin}/clang ${target} -std=c11 -Wall -Werror -fPIE -pie \
        -o build/bin/spike_unix_probe spike_unix_probe.c -Wl,-z,max-page-size=16384
      # The app's own process: both as functions, and ANativeActivity_onCreate the only export.
      ${ndkBin}/clang ${target} -std=c11 -Wall -Werror -fPIC -shared -fvisibility=hidden \
        -DSPIKE_LIBRARY -I build/gen \
        -o build/app/libspike_app.so spike_native_activity.c spike_mobile_host.c \
        spike_unix_probe.c build/gen/*_static.c \
        -L build/lib -llogos_runtime -llogos_spike_module -lmeter_module -lgreeter_module \
        -landroid -Wl,-soname,libspike_app.so -Wl,--no-undefined -Wl,-z,max-page-size=16384
      echo "libspike_app.so exports: $(${ndkBin}/llvm-nm -D --defined-only build/app/libspike_app.so | awk '{print $3}' | tr '\n' ' ')"
      for b in build/bin/* build/app/libspike_app.so; do
        echo "-- $b"
        ${ndkBin}/llvm-readelf -h "$b" | grep -E 'Machine|Type'
        ${ndkBin}/llvm-readelf -d "$b" | grep -E 'NEEDED|RUNPATH' | sed 's/^ */  /'
      done
      echo "the hosts' undefined symbols that load or look up code (none expected):"
      for b in build/bin/spike_mobile_host build/app/libspike_app.so; do
        if ${ndkBin}/llvm-nm -D --undefined-only $b \
            | grep -wE 'dlopen|dlsym|dlvsym|android_dlopen_ext'; then exit 1; fi
      done
      echo "  none"

      echo "== isolation (G106): each library's exports and undefined symbols"
      isolation_ok=1
      exports_of() { ${ndkBin}/llvm-nm -D --defined-only "$1" | awk '{print $3}' | sed 's/@.*//' | sort -u; }
      undefined_of() { ${ndkBin}/llvm-nm -D --undefined-only "$1" | awk '{print $2}' | sed 's/@.*//' | sort -u; }
      needed_of() { ${ndkBin}/llvm-readelf -d "$1" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'; }
      list_names() { sed -n 's/^ *\([A-Za-z0-9_]*\);$/\1/p' "$1" | sort -u; }
      declare -A libof=(
        [runtime]=build/lib/liblogos_runtime.so
        [spike_module]=build/lib/liblogos_spike_module.so
        [meter_module]=build/lib/libmeter_module.so
        [greeter_module]=build/lib/libgreeter_module.so
      )
      declare -A listof=(
        [runtime]=build/lists/runtime.map
        [spike_module]=link/link.map
        [meter_module]=build/lists/meter_module.map
        [greeter_module]=build/lists/greeter_module.map
      )
      names="runtime spike_module meter_module greeter_module"
      for m in $names; do
        exports_of ''${libof[$m]} > build/exports-$m
        undefined_of ''${libof[$m]} > build/undefined-$m
      done
      for m in $names; do
        l=''${libof[$m]}
        echo "-- $m ($l)"
        echo "   exports ($(wc -l < build/exports-$m)): $(tr '\n' ' ' < build/exports-$m | cut -c1-600)"
        list_names ''${listof[$m]} > build/list-$m
        if diff -q build/exports-$m build/list-$m > /dev/null; then
          echo "   exports = its list ($(wc -l < build/list-$m) names): yes"
        else
          echo "   exports = its list: NO"
          diff build/list-$m build/exports-$m | sed 's/^/     /' | head -20 || true
          isolation_ok=0
        fi
        echo "   needs: $(needed_of $l | tr '\n' ' ')"
        others=$(for o in $names; do [ $o = $m ] || cat build/exports-$o; done | sort -u)
        clash=$(comm -12 build/undefined-$m <(printf '%s\n' "$others") | tr '\n' ' ')
        echo "   undefined: $(wc -l < build/undefined-$m); of them defined by another library here: ''${clash:-none}"
        [ -z "$clash" ] || isolation_ok=0
        bad=$(needed_of $l | grep -vxE 'lib(c|m|dl|log)\.so|liblogos_runtime\.so' || true)
        if [ -n "$bad" ]; then echo "   needs a library a phone does not have: $bad"; isolation_ok=0; fi
        # The static symbol table is stripped from these libraries; the dynamic one is what is left.
        ssl=$( { ${ndkBin}/llvm-nm "$l" 2> /dev/null; ${ndkBin}/llvm-nm -D "$l"; } \
          | grep -cE ' [tT] SSL_do_handshake$' || true)
        echo "   BoringSSL (a local SSL_do_handshake): $([ "$ssl" -gt 0 ] && echo carried || echo none)"
      done
      echo "the undefined symbols of each library (all the platform's):"
      for m in $names; do
        echo "-- $m: $(tr '\n' ' ' < build/undefined-$m | cut -c1-4000)"
      done
      if [ $isolation_ok = 1 ]; then echo "ISOLATION_OK"; else echo "ISOLATION_FAILED"; exit 1; fi

      echo "== the app-configs"
      echo "contract roots: meter_module $(${spikeLib}/bin/contract-root ${meterCddl}), greeter_module $(${spikeLib}/bin/contract-root ${greeterCddl})"
      meterCommitment=$(${spikeLib}/bin/contract-root --commitment ${meterCddl})
      greeterCommitment=$(${spikeLib}/bin/contract-root --commitment ${greeterCddl})
      python3 ${../spike/mobile_config.py} build/shell.cbor /data/local/tmp/lcn-m22/run \
        $meterCommitment $greeterCommitment
      python3 ${../spike/mobile_config.py} build/app.cbor /data/user/0/${appId}/files/run \
        $meterCommitment $greeterCommitment
      # The app's own process (G925): spike_module's route to meter_module over local transport,
      # first with the Runtime's own endpoint base (WORK/endpoints, which it makes 0700), then
      # with the framework's files directory itself as the base.
      files=/data/user/0/${appId}/files
      python3 ${../spike/mobile_config.py} build/transport.cbor $files/t \
        $meterCommitment $greeterCommitment --transport
      python3 ${../spike/mobile_config.py} build/files-base.cbor $files/f \
        $meterCommitment $greeterCommitment --transport --endpoint-dir $files
      # A real policy instead of allow-all: the Capability Authority decides.
      python3 ${../spike/mobile_config.py} build/authority.cbor /data/local/tmp/lcn-m22/ca \
        $meterCommitment $greeterCommitment --authority

      echo "== m22-spike.apk (no code of its own, NativeActivity, debuggable)"
      mkdir -p apk/lib/x86_64
      cp build/lib/*.so build/app/libspike_app.so apk/lib/x86_64/
      cp build/bin/spike_mobile_host apk/lib/x86_64/libspike_mobile_host.so
      cp build/bin/spike_unix_probe apk/lib/x86_64/libspike_unix_probe.so
      cat > AndroidManifest.xml <<'EOF'
      <manifest xmlns:android="http://schemas.android.com/apk/res/android" package="${appId}"
          android:versionCode="1" android:versionName="0.1">
        <application android:label="m22 spike" android:hasCode="false"
            android:extractNativeLibs="true">
          <activity android:name="android.app.NativeActivity" android:exported="true">
            <meta-data android:name="android.app.lib_name" android:value="spike_app" />
            <intent-filter>
              <action android:name="android.intent.action.MAIN" />
              <category android:name="android.intent.category.LAUNCHER" />
            </intent-filter>
          </activity>
        </application>
      </manifest>
      EOF
      bt=$(ls -d ${sdkRoot}/build-tools/* | sort -V | tail -1)
      echo "build-tools: $bt"
      "$bt/aapt2" link -o apk-base.apk --manifest AndroidManifest.xml \
        -I ${sdkRoot}/platforms/android-35/android.jar \
        --min-sdk-version ${minApi} --target-sdk-version 35 --debug-mode
      cp apk-base.apk apk-unsigned.apk
      (cd apk && zip -q -0 -r ../apk-unsigned.apk lib)
      "$bt/zipalign" -f -P 16 4 apk-unsigned.apk apk-aligned.apk
      # A key of this build's own: the package is a demo, installed on a throwaway emulator.
      openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 3650 \
        -subj /CN=m22-spike 2> /dev/null
      openssl pkcs8 -topk8 -inform PEM -outform DER -in key.pem -out key.pk8 -nocrypt
      JAVA_HOME=${pkgs.jdk} "$bt/apksigner" sign --key key.pk8 --cert cert.pem \
        --out build/m22-spike.apk apk-aligned.apk
      JAVA_HOME=${pkgs.jdk} "$bt/apksigner" verify build/m22-spike.apk
      python3 -m zipfile -l build/m22-spike.apk | sed 's/^/  /'
      echo "SPIKE_ANDROID_BUILT"
      }
      main 2>&1 | tee build/build.txt
      grep -q '^SPIKE_ANDROID_BUILT$' build/build.txt
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p $out
      cp -r build/lib build/bin build/app build/gen build/lists build/build.txt build/*.cbor \
        build/m22-spike.apk $out/
      cp build/exports-* build/undefined-* build/list-* $out/
      runHook postInstall
    '';
    # The host's strip and patchelf have no business with Android binaries.
    dontFixup = true;
  };

  spikeAndroidApp = pkgs.writeShellApplication {
    name = "spike-android";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gnused
    ];
    text = ''
      sdk=${androidSdk}
      spike=${spikeAndroid}
      appId=${appId}
      systemImage="system-images;android-35;default;x86_64"
      ${builtins.readFile ../spike/run-android.sh}
    '';
  };
in
{
  packages.spike-android-x86_64 = spikeAndroid;
  apps.spike-android = {
    type = "app";
    program = lib.getExe spikeAndroidApp;
  };
}
