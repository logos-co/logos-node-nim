# M2.7 Android Demo App (mobile plan §4 M2.7, §5; Fable rulings [F2], [F3], G106, G925),
# x86_64 Linux only (where logos-sdk-common has android-sdk, android-ndk, and KVM emulator).
#
# Builds BOTH ABIs (`x86_64` and `arm64-v8a`) purely from pinned logos-sdk-common android-sdk
# and android-ndk (`aapt2`, `javac`, `d8`, `zipalign`, `apksigner`, debug key — NO Gradle):
# - `demo-android-x86_64` / `demo-android-arm64`:
#     1. Compiles `liblogos_demo_module.so` using unwrapped Nim (`androidNim`, so nixpkgs'
#        nim-wrapper never overrides `--os:android --cpu:arm64`).
#     2. Runs `mobile-audit` on `liblogos_demo_module.so` with `--exports link/link.exports`
#        and G900's `refuse` list.
#     3. Collects all 5 prebuilt phone `.so` libraries (`runtime`, `storage`, `delivery`,
#        `rln`, `openmetrics`), generates `lcn-common static-table` C bindings, and compiles
#        `libdemo_jni.so` (`-fvisibility=hidden -Wl,-z,max-page-size=16384 -Wl,--no-undefined`).
#     4. Runs full G106 isolation audit across all 6 libraries + `libdemo_jni.so` (exports ==
#        linker lists, 0 cross-library undefined symbols, only platform NEEDED libs, 0
#        dlopen/dlsym/android_dlopen_ext in `libdemo_jni.so`).
#     5. Compiles `MainActivity`, `DemoService`, `DemoJni` with `javac` + `d8`, packages
#        `apk-template.apk` (everything except `assets/app-config.cbor`) and a pre-packed
#        signed/verified `m27-demo-{x86_64,arm64}.apk` with 16 KiB `zipalign -P 16 4`.
# - app `demo-android [DIR]`: boots an API 35 x86_64 KVM emulator, starts host desktop peer
#   `logosd`, generates read-only `assets/app-config.cbor` (`--android-transport`), packs,
#   aligns, signs, verifies, and installs the APK, and executes all §5 steps 1-8 including
#   C2 concurrent storage fetch, Step 7 PSS/fds/threads, 60 s background + [F3] host-stop,
#   10x clean `_exit(0)` shutdowns, and 10x `am force-stop` kill tests.
{
  dc,
  logos-core-nim,
  logos-storage-mobile,
  logos-delivery-mobile,
  logos-rln-mobile,
  openmetrics-mobile,
}:
let
  system = "x86_64-linux";
  inherit (dc)
    pkgs
    lib
    i
    common
    lcnCommon
    deps
    storageDesktop
    deliveryDesktop
    rlnDesktop
    openmetricsDesktop
    logosd
    logosctl
    fetchCddl
    metricsCddl
    demoModuleSrc
    demoTools
    refuse
    moduleLists
    ;

  cp = common.packages.${system};
  androidSdk = cp.android-sdk;
  androidNdk = cp.android-ndk;
  mobileAudit = cp.mobile-audit;

  minApi = "33";
  ndkLlvm = "${androidNdk}/libexec/android-sdk/ndk-bundle/toolchains/llvm/prebuilt/linux-x86_64";
  ndkBin = "${ndkLlvm}/bin";
  sdkRoot = "${androidSdk}/libexec/android-sdk";
  appId = "co.logos.m27demo";

  abis = {
    x86_64 = {
      cpu = "amd64";
      triple = "x86_64-linux-android";
      apkAbi = "x86_64";
    };
    arm64 = {
      cpu = "arm64";
      triple = "aarch64-linux-android";
      apkAbi = "arm64-v8a";
    };
  };

  # [G936] Wrap unwrapped Nim 2.2 so nixpkgs' nim-wrapper does NOT override
  # `--os:android --cpu:arm64` with host `os = "Linux"` / `cpu = "amd64"`.
  androidNimCfg = pkgs.runCommand "nim-android-config" { } ''
    mkdir -p $out
    cp ${pkgs.buildPackages.nim-unwrapped-2_2}/nim/config/* $out/
    chmod -R u+w $out
    cat >> $out/nim.cfg <<'EOF'

    clang.cpp.exe %= "$CXX"
    clang.cpp.linkerexe %= "$CXX"
    clang.exe %= "$CC"
    clang.linkerexe %= "$CC"
    EOF
    cat >> $out/config.nims <<'EOF'

    if existsEnv"NIX_BUILD_CORES" and not existsEnv"IN_NIX_SHELL":
      switch("parallelBuild", getEnv"NIX_BUILD_CORES")
    EOF
  '';
  androidNim = pkgs.writeShellScriptBin "nim" ''
    export NIM_CONFIG_PATH=${androidNimCfg}
    exec ${pkgs.buildPackages.nim-unwrapped-2_2}/bin/nim "$@"
  '';

  demoHostSrc = lib.fileset.toSource {
    root = ../demo;
    fileset = lib.fileset.unions [
      ../demo/demo_host.h
      ../demo/demo_host.c
      ../demo/android
    ];
  };

  t = i.logos-sdk-nim.lib.forSystem system;
  androidNimDerivation = t.mkNimDerivation {
    nim = androidNim;
    inherit deps;
  };

  mkDemoAndroid =
    abi:
    let
      a = abis.${abi};
      target = "--target=${a.triple}${minApi}";
      platformLibs = "${ndkLlvm}/sysroot/usr/lib/${a.triple}/${minApi}";
      runtime = logos-core-nim.packages.${system}."logos-runtime-android-${abi}";
      storage = logos-storage-mobile.packages.${system}."storage-module-android-${abi}";
      delivery = logos-delivery-mobile.packages.${system}."delivery-module-android-${abi}";
      rln = logos-rln-mobile.packages.${system}."rln-module-android-${abi}";
      openmetrics = openmetrics-mobile.packages.${system}."openmetrics-module-android-${abi}";
    in
    androidNimDerivation {
      pname = "lcn-m27-demo-android-${abi}";
      version = "0.1.0";
      src = demoModuleSrc;
      nativeBuildInputs = [
        lcnCommon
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
        mkdir -p build/lib build/app build/gen build/lists build/classes build/dex build/apk/lib/${a.apkAbi}

        main() {
          echo "== 1. demo_module for Android ${abi} (APK ABI ${a.apkAbi}, API ${minApi})"
          nim c --hints:off --mm:orc -d:release --noNimblePath $paths \
            -d:noSignalHandler --import:logos_sdk_common/base/hostsignals \
            -d:demoStorageCddl=${storageDesktop}/storage_module.cddl \
            -d:demoDeliveryCddl=${deliveryDesktop}/delivery_module.cddl \
            -d:demoRlnCddl=${rlnDesktop}/rln_module.cddl \
            -d:demoOpenmetricsCddl=${openmetricsDesktop}/openmetrics_module.cddl \
            -d:demoFetchCddl=${fetchCddl} \
            -d:demoMetricsCddl=${metricsCddl} \
            --os:android --cpu:${a.cpu} --cc:clang --passC:${target} --passL:${target} \
            --passL:-Wl,-soname,liblogos_demo_module.so --passL:-Wl,-z,max-page-size=16384 \
            --passL:-Wl,--version-script=link/link.map \
            --app:lib --nimMainPrefix:liblogos_demo_module --nimcache:$TMPDIR/nc-demo \
            -o:build/lib/liblogos_demo_module.so demo_module.nim
          ${ndkBin}/llvm-strip --strip-unneeded build/lib/liblogos_demo_module.so

          echo "== 2. mobile-audit on liblogos_demo_module.so (${abi}, G910)"
          ${lib.getExe mobileAudit} --platform android-${abi} --platform-libs ${platformLibs} ${refuse} \
            --exports link/link.exports build/lib/liblogos_demo_module.so
          echo "MOBILE_AUDIT_${abi}_OK"

          echo "== 3. all 6 phone libraries (${abi})"
          cp ${runtime}/lib/liblogos_runtime.so \
             ${storage}/lib/liblogos_storage_module.so \
             ${delivery}/lib/liblogos_delivery_module.so \
             ${rln}/lib/liblogos_rln_module.so \
             ${openmetrics}/lib/liblogos_openmetrics_module.so \
             build/lib/
          chmod u+w build/lib/*.so
          ls -lh build/lib

          echo "== 4. linker export lists & lcn-common static-table"
          cp gen/demo_module_kit.map build/lists/demo_module.map
          cp ${moduleLists.storage_module.linux} build/lists/storage_module.map
          cp ${moduleLists.delivery_module.linux} build/lists/delivery_module.map
          cp ${moduleLists.rln_module.linux} build/lists/rln_module.map
          cp ${moduleLists.openmetrics_module.linux} build/lists/openmetrics_module.map
          { echo "{ global:"; sed -nE 's/^logos_result_t (logos_runtime_[a-z_]+)\(.*/  \1;/p' \
              ${runtime}/include/logos_runtime.h | sort -u; echo "local: *; };"; } > build/lists/runtime.map

          for m in demo_module storage_module delivery_module rln_module openmetrics_module; do
            lcn-common static-table --out:build/gen --module:$m build/lists/$m.map
          done
          cp ${runtime}/include/logos_runtime.h ${runtime}/include/logos_types.h build/gen/
          ls -l build/gen

          echo "== 5. libdemo_jni.so (${abi}, NDK clang, -Wl,-z,max-page-size=16384)"
          ${ndkBin}/clang ${target} -std=c11 -O2 -Wall -Werror -fPIC -shared -fvisibility=hidden \
            -I build/gen -I ${demoHostSrc} \
            -o build/app/libdemo_jni.so \
            ${demoHostSrc}/android/jni/demo_jni.c ${demoHostSrc}/demo_host.c build/gen/*_static.c \
            -L build/lib \
            -llogos_runtime -llogos_demo_module -llogos_storage_module -llogos_delivery_module \
            -llogos_rln_module -llogos_openmetrics_module \
            -landroid -llog \
            -Wl,-soname,libdemo_jni.so -Wl,--no-undefined -Wl,-z,max-page-size=16384
          ${ndkBin}/llvm-strip --strip-unneeded build/app/libdemo_jni.so
          ${ndkBin}/llvm-readelf -h build/app/libdemo_jni.so | grep -E 'Machine|Type'
          ${ndkBin}/llvm-readelf -d build/app/libdemo_jni.so | grep -E 'NEEDED|SONAME' | sed 's/^ */  /'
          jni_exports=$(${ndkBin}/llvm-nm -D --defined-only build/app/libdemo_jni.so | awk '{print $3}' | sort -u)
          echo "libdemo_jni.so exports:"
          printf '%s\n' "$jni_exports" | sed 's/^/  /'
          bad_jni_exp=$(printf '%s\n' "$jni_exports" | grep -v '^Java_co_logos_m27demo_DemoJni_' || true)
          if [ -n "$bad_jni_exp" ]; then
            echo "ERROR: unexpected libdemo_jni.so exports: $bad_jni_exp"
            exit 1
          fi
          echo "libdemo_jni.so forbidden loader symbols (dlopen/dlsym/dlvsym/android_dlopen_ext):"
          if ${ndkBin}/llvm-nm -D --undefined-only build/app/libdemo_jni.so \
              | grep -wE 'dlopen|dlsym|dlvsym|android_dlopen_ext'; then
            echo "ERROR: libdemo_jni.so references forbidden dynamic loader symbols"
            exit 1
          fi
          echo "  none"

          echo "== 6. G106 isolation audit across all 6 libraries (${abi})"
          isolation_ok=1
          exports_of() { ${ndkBin}/llvm-nm -D --defined-only "$1" | awk '{print $3}' | sed 's/@.*//' | sort -u; }
          undefined_of() { ${ndkBin}/llvm-nm -D --undefined-only "$1" | awk '{print $2}' | sed 's/@.*//' | sort -u; }
          needed_of() { ${ndkBin}/llvm-readelf -d "$1" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'; }
          list_names() { sed -n 's/^ *\([A-Za-z0-9_]*\);$/\1/p' "$1" | sort -u; }
          platform_so_list=$(ls -1 ${platformLibs}/*.so 2>/dev/null | xargs -n1 basename | sort -u)

          declare -A libof=(
            [runtime]=build/lib/liblogos_runtime.so
            [demo_module]=build/lib/liblogos_demo_module.so
            [storage_module]=build/lib/liblogos_storage_module.so
            [delivery_module]=build/lib/liblogos_delivery_module.so
            [rln_module]=build/lib/liblogos_rln_module.so
            [openmetrics_module]=build/lib/liblogos_openmetrics_module.so
          )
          declare -A listof=(
            [runtime]=build/lists/runtime.map
            [demo_module]=link/link.map
            [storage_module]=build/lists/storage_module.map
            [delivery_module]=build/lists/delivery_module.map
            [rln_module]=build/lists/rln_module.map
            [openmetrics_module]=build/lists/openmetrics_module.map
          )
          names="runtime demo_module storage_module delivery_module rln_module openmetrics_module"
          for m in $names; do
            exports_of ''${libof[$m]} > build/exports-$m
            undefined_of ''${libof[$m]} > build/undefined-$m
          done
          for m in $names; do
            l=''${libof[$m]}
            echo "-- $m ($l)"
            list_names ''${listof[$m]} > build/list-$m
            exp_cnt=$(wc -l < build/exports-$m)
            lst_cnt=$(wc -l < build/list-$m)
            if diff -q build/exports-$m build/list-$m > /dev/null; then
              echo "   exports == linker list ($exp_cnt names): YES"
            else
              echo "   exports == linker list ($exp_cnt vs $lst_cnt): NO"
              diff build/list-$m build/exports-$m | sed 's/^/     /' | head -20 || true
              isolation_ok=0
            fi
            needs=$(needed_of $l)
            echo "   NEEDED: $(printf '%s' "$needs" | tr '\n' ' ')"
            while IFS= read -r dep; do
              [ -z "$dep" ] && continue
              if ! printf '%s\n' "$platform_so_list" | grep -qxF "$dep"; then
                echo "   ERROR: non-platform NEEDED library: $dep"
                isolation_ok=0
              fi
            done <<< "$needs"
            others=$(for o in $names; do [ $o = $m ] || cat build/exports-$o; done | sort -u)
            clash=$(comm -12 build/undefined-$m <(printf '%s\n' "$others") | tr '\n' ' ')
            echo "   undefined: $(wc -l < build/undefined-$m); cross-library clashes: ''${clash:-none}"
            [ -z "$clash" ] || isolation_ok=0
            if grep -qx 'SSL_do_handshake' build/exports-$m; then
              echo "   ERROR: SSL_do_handshake exported!"
              isolation_ok=0
            fi
          done
          if [ $isolation_ok = 1 ]; then
            echo "G106_ISOLATION_${abi}_OK"
          else
            echo "G106_ISOLATION_${abi}_FAILED"
            exit 1
          fi

          echo "== 7. Java compilation (javac + d8) and APK assembly (${abi}, NO Gradle)"
          bt=$(ls -d ${sdkRoot}/build-tools/* | sort -V | tail -1)
          echo "build-tools: $bt"
          cp -r ${demoHostSrc}/android/src build/java
          ${pkgs.jdk}/bin/javac --release 11 \
            -classpath ${sdkRoot}/platforms/android-35/android.jar \
            -d build/classes \
            build/java/co/logos/m27demo/DemoJni.java \
            build/java/co/logos/m27demo/DemoService.java \
            build/java/co/logos/m27demo/MainActivity.java
          JAVA_HOME=${pkgs.jdk} "$bt/d8" --min-api ${minApi} \
            --lib ${sdkRoot}/platforms/android-35/android.jar \
            --output build/dex \
            $(find build/classes -name '*.class')
          ls -lh build/dex/classes.dex

          # Assemble apk-template.apk (binary AndroidManifest.xml + classes.dex + uncompressed lib/<abi>/*.so)
          "$bt/aapt2" link -o build/apk-base.apk \
            --manifest ${demoHostSrc}/android/AndroidManifest.xml \
            -I ${sdkRoot}/platforms/android-35/android.jar \
            --min-sdk-version ${minApi} --target-sdk-version 35 --debug-mode
          cp build/lib/*.so build/app/libdemo_jni.so build/apk/lib/${a.apkAbi}/
          cp build/dex/classes.dex build/apk/
          cp build/apk-base.apk build/apk-template.apk
          (cd build/apk && zip -q -0 -r ../apk-template.apk classes.dex lib)

          # Generate sample read-only app-config.cbor (with --android-transport) for pre-packed verified APK
          ${demoTools}/bin/demo-config \
            --out build/sample-app-config.cbor \
            --base /data/user/0/${appId}/files/run \
            --storage-pkg ${storageDesktop} \
            --delivery-pkg ${deliveryDesktop} \
            --rln-pkg ${rlnDesktop} \
            --openmetrics-pkg ${openmetricsDesktop} \
            --fetch-cddl ${fetchCddl} \
            --metrics-cddl ${metricsCddl} \
            --listen-ip 0.0.0.0 \
            --openmetrics-port 0 \
            --android-transport

          mkdir -p build/apk-assets/assets
          cp build/sample-app-config.cbor build/apk-assets/assets/app-config.cbor
          cp build/apk-template.apk build/apk-unsigned.apk
          (cd build/apk-assets && zip -q -0 ../apk-unsigned.apk assets/app-config.cbor)

          "$bt/zipalign" -f -P 16 4 build/apk-unsigned.apk build/apk-aligned.apk
          openssl req -x509 -newkey rsa:2048 -nodes \
            -keyout build/debug-key.pem -out build/debug-cert.pem -days 3650 \
            -subj /CN=lcn-m27-demo 2>/dev/null
          openssl pkcs8 -topk8 -inform PEM -outform DER \
            -in build/debug-key.pem -out build/debug-key.pk8 -nocrypt
          JAVA_HOME=${pkgs.jdk} "$bt/apksigner" sign \
            --key build/debug-key.pk8 --cert build/debug-cert.pem \
            --out build/m27-demo-${abi}.apk build/apk-aligned.apk
          JAVA_HOME=${pkgs.jdk} "$bt/apksigner" verify build/m27-demo-${abi}.apk
          "$bt/zipalign" -c -P 16 4 build/m27-demo-${abi}.apk
          echo "APK contents (m27-demo-${abi}.apk):"
          python3 -m zipfile -l build/m27-demo-${abi}.apk | sed 's/^/  /'
          echo "DEMO_ANDROID_${abi}_BUILT"
        }

        main 2>&1 | tee build/build.txt
        grep -q '^DEMO_ANDROID_${abi}_BUILT$' build/build.txt
        runHook postBuild
      '';
      installPhase = ''
        runHook preInstall
        mkdir -p $out
        cp -r build/lib build/app build/gen build/lists build/build.txt \
          build/apk-template.apk build/m27-demo-${abi}.apk \
          build/debug-key.pk8 build/debug-cert.pem \
          build/exports-* build/undefined-* build/list-* $out/
        runHook postInstall
      '';
      dontFixup = true;
    };

  demoX86 = mkDemoAndroid "x86_64";
  demoArm64 = mkDemoAndroid "arm64";

  demoAndroidApp = pkgs.writeShellApplication {
    name = "demo-android";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gnused
      pkgs.gawk
      pkgs.jq
      pkgs.zip
      pkgs.python3
      pkgs.jdk
    ];
    text = ''
      sdk=${androidSdk}
      jdk=${pkgs.jdk}
      demoX86=${demoX86}
      demoArm64=${demoArm64}
      DEMO_TOOLS=${demoTools}
      LOGOSD_PKG=${logosd}
      LOGOSCTL=${logosctl}/bin/logosctl
      MODULE_HOST=${logosd}/libexec/logos-core/logos-module-host
      STORAGE_PKG=${storageDesktop}
      DELIVERY_PKG=${deliveryDesktop}
      RLN_PKG=${rlnDesktop}
      OPENMETRICS_PKG=${openmetricsDesktop}
      FETCH_CDDL=${fetchCddl}
      METRICS_CDDL=${metricsCddl}
      appId=${appId}
      systemImage="system-images;android-35;default;x86_64"
      ${builtins.readFile ../demo/run-demo-android.sh}
    '';
  };
in
{
  packages = {
    demo-android-x86_64 = demoX86;
    demo-android-arm64 = demoArm64;
  };
  apps.demo-android = {
    type = "app";
    program = lib.getExe demoAndroidApp;
  };
}
