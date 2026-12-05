# M2.2 on the iOS simulator (mobile plan §5; README.md), aarch64-darwin only.
#
# - `spike-ios-kit`: what the app needs that Nix can build: spike_module's sources for a phone
#   (`-d:spikeMobile`) with a nimble.paths naming the locked dependencies, the tables `lcn-common
#   static-table` writes from each library's ld64 list (spike_module's kit list, the Rust SDK's
#   meter_module.exports, the C++ template's greeter_module.exp), the host's C sources, and
#   mobile_config.py.
# - the app `build-ios-spike [DIR]`: needs Xcode, which Nix does not pin (D31, I47). It runs the
#   three SDKs' own iOS builds (core's build-ios-runtime, the Rust SDK's build-ios-meter-module,
#   the C++ SDK's build-ios-template), builds spike_module and spike_mobile_host for the arm64
#   simulator with Xcode's clang, prints the isolation evidence, creates a simulator from the
#   newest iOS runtime installed (as logos-sdk-common's test-ios), runs the host in it, deletes
#   the simulator, and writes DIR/transcript.txt (default build/spike-ios).
{
  pkgs,
  lib,
  i,
  common,
  lcnCommon,
  deps,
  nim,
  spikeMobileSrc,
  spikeLib,
  meterCddl,
  greeterCddl,
  ...
}:
let
  system = "aarch64-darwin";
  mobileAudit = common.packages.${system}.mobile-audit;
  rustRendered = i.logos-sdk-rust.packages.${system}.rendered;
  logosSdkCpp = i.logos-sdk-cpp.packages.${system}.logos-sdk-cpp;
  buildIosRuntime = i.logos-core-nim.apps.${system}.build-ios-runtime.program;
  buildIosMeter = i.logos-sdk-rust.apps.${system}.build-ios-meter-module.program;
  buildIosTemplate = i.logos-sdk-cpp.apps.${system}.build-ios-template.program;

  refuse = lib.escapeShellArgs (
    map (s: "--refuse=${s}") [
      "dlopen"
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

  kit =
    pkgs.runCommand "lcn-mobile-spike-ios-kit"
      {
        nativeBuildInputs = [
          lcnCommon
          logosSdkCpp
        ];
      }
      ''
        mkdir -p $out/lists $out/gen $out/c $out/roots $out/commitments
        for m in meter_module:${meterCddl} greeter_module:${greeterCddl}; do
          ${spikeLib}/bin/contract-root ''${m#*:} > $out/roots/''${m%%:*}.hex
          ${spikeLib}/bin/contract-root --commitment ''${m#*:} > $out/commitments/''${m%%:*}.hex
        done
        cp -r ${spikeMobileSrc} $out/src
        chmod -R u+w $out/src
        # The locked dependencies, named the way `nimble setup -l` would (as core's build-ios-runtime).
        echo '--noNimblePath' > $out/src/nimble.paths
        while read -r src; do
          srcDir=$(sed -nE 's/^[[:space:]]*srcDir[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p' \
            "$src"/*.nimble | head -1)
          echo "--path:\"$src''${srcDir:+/$srcDir}\"" >> $out/src/nimble.paths
        done <<'EOF'
        ${lib.concatMapStringsSep "\n" (d: "${d.src}") (lib.attrValues deps)}
        EOF
        cp ${spikeMobileSrc}/gen/spike_module_kit.exports $out/lists/spike_module.exports
        cp ${rustRendered}/goldens/meter_module/meter_module.exports $out/lists/meter_module.exports
        lcn-common describe --out:cppgen ${greeterCddl}
        logos-cpp-gen render cppgen/greeter_module.lcnbd --out:cppgen
        cp cppgen/greeter_module.exp $out/lists/greeter_module.exp
        for l in spike_module.exports meter_module.exports greeter_module.exp; do
          lcn-common static-table --out:$out/gen --module:''${l%.*} $out/lists/$l
        done
        lcn-common logos-runtime --out:$out/gen
        lcn-common logos-types --out:$out/gen
        sed -nE 's/^logos_result_t (logos_runtime_[a-z_]+)\(.*/_\1/p' $out/gen/logos_runtime.h \
          | sort -u > $out/lists/runtime.exports
        cp ${../spike/spike_mobile_host.c} $out/c/spike_mobile_host.c
        cp ${../spike/spike_probe.h} $out/c/spike_probe.h
        cp ${../spike/mobile_config.py} $out/c/mobile_config.py
      '';

  buildIosSpike = pkgs.writeShellApplication {
    name = "build-ios-spike";
    runtimeInputs = [
      nim
      mobileAudit
      pkgs.coreutils
      pkgs.gnused
      pkgs.gnugrep
      pkgs.jq
      pkgs.python3
    ];
    text = ''
      kit=${kit}
      buildRuntime=${buildIosRuntime}
      buildMeter=${buildIosMeter}
      buildTemplate=${buildIosTemplate}
      meterCddl=${meterCddl}
      greeterCddl=${greeterCddl}
      refuse=(${refuse})
      ${builtins.readFile ../spike/run-ios.sh}
    '';
    meta.description = "Build the M2.2 spike for the arm64 iOS simulator with Xcode and run it in a simulator of its own";
  };
in
{
  packages.spike-ios-kit = kit;
  apps.build-ios-spike = {
    type = "app";
    program = lib.getExe buildIosSpike;
    inherit (buildIosSpike) meta;
  };
}
