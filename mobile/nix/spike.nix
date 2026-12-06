# M2.2, the early spike (mobile plan §5 steps 1-5 and 8; README.md). Everything comes from
# lcn-node's own lock: the SDKs, core, logosd and the four desktop module packages at the tips
# lcn-node v0.5.0 locks.
#
# - `spike-lib`: spike_module (spike/spike_module.nim), the orchestration instance, and the two
#   configuration writers (spike-config, peer-config).
# - `spike-desktop`: the tables (`lcn-common static-table`, from each library's linker list), the
#   host (spike/spike_host.c) linked with liblogos_runtime and the five module libraries, the
#   isolation evidence (G106: `nm` exports and undefined symbols, NEEDED libraries, BoringSSL),
#   and one run (spike/run-desktop.sh) beside a second delivery node under logosd. Its output
#   is the transcript; the build fails when a step does.
{ system, lcn-node, logos-core-nim }:
let
  i = lcn-node.inputs;
  t = i.logos-sdk-nim.lib.forSystem system;
  inherit (t) pkgs nim;
  lib = pkgs.lib;
  isDarwin = pkgs.stdenv.hostPlatform.isDarwin;
  dylib = pkgs.stdenv.hostPlatform.extensions.sharedLibrary;

  common = i.logos-sdk-common;
  lcnCommon = common.packages.${system}.lcn-common;
  lcnGen = i.logos-sdk-nim.packages.${system}.lcn-gen;
  liblogosRuntime = logos-core-nim.packages.${system}.liblogos-runtime;
  node = lcn-node.packages.${system};
  storage = node.storage-module;
  delivery = node.delivery-module;
  rln = node.rln-module;
  openmetrics = node.openmetrics-module;
  logosd = node.logosd;
  logosctl = node.logosctl;

  fetchCddl = "${common}/logos_sdk_common/contracts/lcn_storage_fetch.cddl";
  metricsCddl = "${common}/logos_sdk_common/contracts/lcn_metrics_source.cddl";

  deps =
    i.logos-sdk-nim.lib.mkDeps {
      inherit pkgs;
      lockFile = "${logos-core-nim}/nimble.lock";
      hashesFile = "${logos-core-nim}/nix/nimble-deps.json";
      overrides = {
        logos_sdk_common = common;
        logos_sdk = i.logos-sdk-nim;
      };
    }
    // {
      logos_core = {
        name = "logos_core";
        version = "0.5.2";
        dirName = "logos_core-rev-${logos-core-nim.rev or "local"}";
        src = logos-core-nim;
      };
    };
  nimDerivation = t.mkNimDerivation { inherit nim deps; };

  # Each library's linker list as its own build has it (ld64's list, then GNU ld's), and the
  # library.
  lists = {
    storage_module = {
      darwin = "${i.logos-storage-nim}/generated/storage_module_kit.exports";
      linux = "${i.logos-storage-nim}/generated/storage_module_kit.map";
      lib = "${storage}/lib/liblogos_storage_module${dylib}";
    };
    delivery_module = {
      darwin = "${i.logos-delivery}/generated/delivery_module_kit.exports";
      linux = "${i.logos-delivery}/generated/delivery_module_kit.map";
      lib = "${delivery}/lib/liblogos_delivery_module${dylib}";
    };
    rln_module = {
      darwin = "${rln}/rln_module.exports";
      linux = "${rln}/rln_module.map";
      lib = "${rln}/lib/liblogos_rln_module${dylib}";
    };
    openmetrics_module = {
      darwin = "${openmetrics.generated}/openmetrics_module.exp";
      linux = "${openmetrics.generated}/openmetrics_module.map";
      lib = "${openmetrics}/lib/liblogos_openmetrics_module${dylib}";
    };
    spike_module = {
      darwin = "${spikeLib}/share/spike/spike_module_kit.exports";
      linux = "${spikeLib}/share/spike/spike_module_kit.map";
      lib = "${spikeLib}/lib/liblogos_spike_module${dylib}";
    };
  };
  listOf = m: if isDarwin then lists.${m}.darwin else lists.${m}.linux;
  # The name `lcn-common static-table` reads the list's kind from.
  listName =
    m:
    m
    + (
      if !isDarwin then
        ".map"
      else if m == "openmetrics_module" then
        ".exp"
      else
        ".exports"
    );

  # spike_module's Nim sources, for every build of it.
  spikeNimSrc = lib.fileset.toSource {
    root = ../spike;
    fileset = lib.fileset.fileFilter (f: f.hasExt "nim") ../spike;
  };

  spikeLib = nimDerivation {
    pname = "lcn-mobile-spike-lib";
    version = "0.1.0";
    src = spikeNimSrc;
    nativeBuildInputs = [
      lcnGen
      lcnCommon
    ];
    buildPhase = ''
      runHook preBuild
      paths=$(sed -n 's/^--path:"\(.*\)"$/--path:\1/p' nimble.paths)
      mkdir -p gen build
      lcn-gen calls --out:gen --interface:${fetchCddl} --interface:${metricsCddl} \
        ${storage}/storage_module.cddl
      lcn-gen calls --out:gen --interface:${metricsCddl} ${delivery}/delivery_module.cddl
      lcn-gen calls --out:gen ${rln}/rln_module.cddl
      lcn-gen calls --out:gen ${openmetrics}/openmetrics_module.cddl
      lcn-gen kit --module:spike_module --out:gen
      # The library's link list: the kit's, and the host's one entry point.
      cp gen/spike_module_kit.exports build/link.exports
      echo _lcn_spike_run >> build/link.exports
      awk '{ print } /^  global:$/ { print "    lcn_spike_run;" }' gen/spike_module_kit.map > build/link.map
      grep -q lcn_spike_run build/link.map
      # The kit's rule for exported procedures (bindingEnter or kitEnter first).
      lcn-common lint-callbacks spike_module.nim spike_delivery.nim
      common="--hints:off --mm:orc -d:release --noNimblePath $paths"
      nim c $common -d:noSignalHandler --import:logos_sdk_common/base/hostsignals \
        -d:spikeStorageCddl=${storage}/storage_module.cddl \
        -d:spikeDeliveryCddl=${delivery}/delivery_module.cddl \
        -d:spikeRlnCddl=${rln}/rln_module.cddl \
        -d:spikeOpenmetricsCddl=${openmetrics}/openmetrics_module.cddl \
        -d:spikeFetchCddl=${fetchCddl} -d:spikeMetricsCddl=${metricsCddl} \
        ${
          if isDarwin then
            "--passL:-Wl,-exported_symbols_list,build/link.exports --passL:-Wl,-install_name,@rpath/liblogos_spike_module.dylib"
          else
            "--passL:-Wl,--version-script=build/link.map --passL:-Wl,-soname,liblogos_spike_module.so"
        } \
        --app:lib --nimMainPrefix:liblogos_spike_module --nimcache:$TMPDIR/nc-spike \
        -o:build/liblogos_spike_module${dylib} spike_module.nim
      nim c $common --nimcache:$TMPDIR/nc-config -o:build/spike-config spike_config.nim
      nim c $common --nimcache:$TMPDIR/nc-mobile-config -o:build/mobile-config mobile_config.nim
      nim c $common --nimcache:$TMPDIR/nc-root -o:build/contract-root contract_root.nim
      nim c $common --path:${i.logosd-nim} --path:${lcn-node}/src --nimcache:$TMPDIR/nc-peer \
        -o:build/peer-config peer_config.nim
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      install -Dm755 build/liblogos_spike_module${dylib} $out/lib/liblogos_spike_module${dylib}
      install -Dm755 build/spike-config $out/bin/spike-config
      install -Dm755 build/mobile-config $out/bin/mobile-config
      install -Dm755 build/peer-config $out/bin/peer-config
      install -Dm755 build/contract-root $out/bin/contract-root
      install -Dm644 -t $out/share/spike gen/spike_module_kit.exports gen/spike_module_kit.map \
        build/link.exports build/link.map
      runHook postInstall
    '';
  };

  modules = [
    "spike_module"
    "storage_module"
    "delivery_module"
    "rln_module"
    "openmetrics_module"
  ];

  # A library's exported names, its undefined names, its NEEDED libraries, a list's names.
  nmTools =
    if isDarwin then
      ''
        exports_of() { nm -gU "$1" | awk '{print $3}' | sed 's/^_//' | sort -u; }
        undefined_of() { nm -u "$1" | sed 's/^_//' | sort -u; }
        needed_of() { otool -L "$1" | tail -n +2 | awk '{print $1}'; }
        list_names() { sed -n 's/^_\([A-Za-z0-9_]*\)$/\1/p' "$1" | sort -u; }
      ''
    else
      ''
        exports_of() { nm -D --defined-only "$1" | awk '{print $3}' | sed 's/@.*//' | sort -u; }
        undefined_of() { nm -D --undefined-only "$1" | awk '{print $2}' | sed 's/@.*//' | sort -u; }
        needed_of() { readelf -d "$1" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'; }
        list_names() { sed -n 's/^ *\([A-Za-z0-9_]*\);$/\1/p' "$1" | sort -u; }
      '';

  spikeDesktop =
    pkgs.runCommandCC "lcn-mobile-spike-desktop"
      {
        nativeBuildInputs = [
          lcnCommon
          pkgs.jq
          pkgs.python3
        ]
        ++ (if isDarwin then [ pkgs.darwin.cctools ] else [ pkgs.binutils ]);
      }
      ''
        set -euo pipefail
        mkdir -p work && cd work
        ${nmTools}
        main() {
        echo "== the lists each library links with"
        mkdir -p lists gen
        ${lib.concatMapStrings (m: ''
          cp ${listOf m} lists/${listName m}
          echo "-- ${m}: ${listOf m}"
        '') modules}

        echo "== lcn-common static-table"
        ${lib.concatMapStrings (m: ''
          lcn-common static-table --out:gen --module:${m} lists/${listName m}
        '') modules}
        lcn-common logos-runtime --out:gen
        lcn-common logos-types --out:gen
        ls gen

        echo "== the host"
        cp ${../spike/spike_host.c} spike_host.c
        cp ${../spike/spike_probe.h} spike_probe.h
        for f in gen/*_static.c spike_host.c; do
          cc -std=c11 -Wall -Werror -I gen -c "$f" -o "$(basename "$f" .c).o"
        done
        cc -o spike_host spike_host.o *_static.o \
          -L${liblogosRuntime}/lib -llogos_runtime \
          ${lib.concatMapStrings (m: "-L${builtins.dirOf lists.${m}.lib} -llogos_${m} ") modules} \
          -Wl,-rpath,${liblogosRuntime}/lib \
          ${lib.concatMapStrings (m: "-Wl,-rpath,${builtins.dirOf lists.${m}.lib} ") modules}
        needed_of spike_host | sed 's/^/  needs /'
        echo "the host's undefined symbols that load or look up code (none expected):"
        if undefined_of spike_host | grep -E '^(dlopen|dlsym|dlvsym|android_dlopen_ext)$'; then exit 1; fi
        echo "  none"

        echo "== isolation (G106): each library's exports and undefined symbols"
        libs="runtime:${liblogosRuntime}/lib/liblogos_runtime${dylib}"
        ${lib.concatMapStrings (m: ''
          libs="$libs ${m}:${lists.${m}.lib}"
        '') modules}
        : > all-exports
        for e in $libs; do exports_of "''${e#*:}" | sed "s/^/''${e%%:*} /" >> all-exports; done
        isolation_ok=1
        for e in $libs; do
          name=''${e%%:*}; path=''${e#*:}
          exports_of "$path" > "exports-$name"
          undefined_of "$path" > "undefined-$name"
          echo "-- $name ($path)"
          echo "   exports ($(wc -l < "exports-$name" | tr -d ' ')): $(tr '\n' ' ' < "exports-$name" | cut -c1-3000)"
          if [ "$name" = runtime ]; then
            printf '%s\n' logos_runtime_create logos_runtime_destroy logos_runtime_register_binding \
              logos_runtime_request_shutdown logos_runtime_start logos_runtime_wait_for_shutdown \
              | sort > list-runtime
          elif [ "$name" = spike_module ]; then
            list_names ${
              if isDarwin then "${spikeLib}/share/spike/link.exports" else "${spikeLib}/share/spike/link.map"
            } > "list-$name"
          else
            list_names "$(ls lists/$name.* | head -1)" > "list-$name"
          fi
          extra=$(comm -23 "exports-$name" "list-$name" | tr '\n' ' ')
          missing=$(comm -13 "exports-$name" "list-$name" | tr '\n' ' ')
          if [ -z "$extra$missing" ]; then
            echo "   exports = its list ($(wc -l < "list-$name" | tr -d ' ') names): yes"
          elif [ "$name" = runtime ] && [ -z "$missing" ]; then
            echo "   FINDING: $(echo $extra | wc -w | tr -d ' ') exports beyond the Host Embedding API's six: $extra"
            echo "   (core nix/core.nix links the desktop library with no export list; its Android and iOS builds, nix/mobile.nix, link with link/logos_runtime.map)"
          else
            echo "   exports = its list: NO; beyond it: ''${extra:-none}; missing: ''${missing:-none}"
            isolation_ok=0
          fi
          echo "   needs: $(needed_of "$path" | tr '\n' ' ')"
          # An undefined symbol another library of this process defines: none may be.
          clash=$(grep -v "^$name " all-exports | awk '{print $2}' | sort -u | comm -12 - "undefined-$name" | tr '\n' ' ')
          echo "   undefined: $(wc -l < "undefined-$name" | tr -d ' '); of them defined by another library here: ''${clash:-none}"
          [ -z "$clash" ] || isolation_ok=0
          ssl=$(nm "$path" 2>/dev/null | grep -cE ' [tT] _?SSL_do_handshake$' || true)
          echo "   BoringSSL (a local SSL_do_handshake): $([ "$ssl" -gt 0 ] && echo carried || echo none)"
        done
        echo "the undefined symbols of each module library (all the platform's):"
        for m in ${lib.concatStringsSep " " modules}; do
          echo "-- $m: $(tr '\n' ' ' < "undefined-$m" | cut -c1-6000)"
        done
        if [ $isolation_ok = 1 ]; then echo "ISOLATION_OK"; else echo "ISOLATION_FAILED"; fi

        echo "== the run"
        export HOME=$PWD/home
        mkdir -p $HOME
        W=$PWD/run
        mkdir -p $W
        SPIKE_HOST=$PWD/spike_host
        SPIKE_CONFIG=${spikeLib}/bin/spike-config
        PEER_CONFIG=${spikeLib}/bin/peer-config
        LOGOSCTL=${logosctl}/bin/logosctl
        LOGOSD_PKG=${logosd}
        MODULE_HOST=${logosd}/libexec/logos-core/logos-module-host
        STORAGE_PKG=${storage}
        DELIVERY_PKG=${delivery}
        RLN_PKG=${rln}
        OPENMETRICS_PKG=${openmetrics}
        FETCH_CDDL=${fetchCddl}
        METRICS_CDDL=${metricsCddl}
        export PATH=${logosd}/bin:$PATH
        code=0
        run_desktop() { source ${../spike/run-desktop.sh}; }
        run_desktop || code=$?
        echo "run exit $code"
        if [ $code = 0 ] && [ $isolation_ok = 1 ]; then echo "SPIKE_DESKTOP_OK"; fi
        return 0
        }
        main 2>&1 | tee transcript.txt
        mkdir -p $out
        cp -r transcript.txt gen lists exports-* undefined-* list-* $out/
        cp run/peer-events.jsonl run/peer-sends.jsonl $out/ 2>/dev/null || true
        cp -r run/peer/logs $out/peer-logs 2>/dev/null || true
        grep -q '^SPIKE_DESKTOP_OK$' transcript.txt
      '';
  # The phone builds (README.md): spike_module with `-d:spikeMobile`, which calls the SDKs'
  # example modules, M1.8's Rust meter_module and M1.7's C++ greeter_module. Its sources, with
  # the calls lcn-gen writes from the two contracts and the library's link lists, are the same
  # for Android (built here) and iOS (built by the host's Xcode when the app runs).
  meterCddl = "${common}/spec/mirrors/IFC/3.9.1.module.cddl";
  greeterCddl = "${i.logos-sdk-cpp}/template/contracts/greeter_module.cddl";
  spikeMobileSrc =
    pkgs.runCommand "lcn-mobile-spike-mobile-src"
      {
        nativeBuildInputs = [
          lcnGen
          lcnCommon
        ];
      }
      ''
        cp -r ${spikeNimSrc} $out
        chmod -R u+w $out
        cd $out
        mkdir -p gen link
        lcn-gen calls --out:gen ${meterCddl}
        lcn-gen calls --out:gen ${greeterCddl}
        lcn-gen kit --module:spike_module --out:gen
        cp gen/spike_module_kit.exports link/link.exports
        echo _lcn_spike_run >> link/link.exports
        awk '{ print } /^  global:$/ { print "    lcn_spike_run;" }' gen/spike_module_kit.map > link/link.map
        grep -q lcn_spike_run link/link.map
        lcn-common lint-callbacks spike_module.nim spike_examples.nim
      '';
  phone = {
    inherit
      pkgs
      lib
      i
      logos-core-nim
      common
      lcnCommon
      nimDerivation
      deps
      nim
      spikeMobileSrc
      spikeLib
      meterCddl
      greeterCddl
      ;
  };
  android =
    if system == "x86_64-linux" then
      import ./spike-android.nix phone
    else
      {
        packages = { };
        apps = { };
      };
  ios =
    if system == "aarch64-darwin" then
      import ./spike-ios.nix phone
    else
      {
        packages = { };
        apps = { };
      };
in
{
  packages = {
    spike-lib = spikeLib;
    spike-desktop = spikeDesktop;
    spike-mobile-src = spikeMobileSrc;
  }
  // android.packages
  // ios.packages;
  apps = android.apps // ios.apps;
}
