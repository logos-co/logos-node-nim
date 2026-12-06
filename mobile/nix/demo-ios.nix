# M2.7 iOS Demo App (mobile plan §4 M2.7, §5; Fable rulings [F2], [F3], G106, G340),
# aarch64-darwin only.
#
# - `demo-ios-kit`: everything Nix can build purely for iOS: `demo_module` sources with
#   locked `nimble.paths`, `lcn-common static-table` C sources from each of the 5 modules'
#   Mach-O export lists, `logos_runtime.h` / `logos_types.h`, `demo_host.{h,c}`, and the
#   Swift UIKit app sources (`DemoApp.swift`, `DemoBridge.h`, `Info.plist`).
# - app `build-ios-demo [DIR]`: needs Xcode with an iOS simulator runtime (not pinned by
#   Nix; D31, I47). Builds all 6 iOS libraries (for both `iphoneos` arm64 and `iphonesimulator`
#   arm64), runs `mobile-audit` and full G106 isolation checks across both slices, builds and
#   signs `DemoApp.app` with all 6 libraries embedded in `DemoApp.app/Frameworks/`, boots a
#   throwaway iOS Simulator from the newest installed runtime, executes all §5 steps (1-8,
#   60 s background/resume + [F3] host stop, 10x clean `_exit(0)` shutdown, 10x `kill -9`),
#   deletes the simulator, and writes `DIR/transcript.txt` ending in `DEMO_IOS_OK`.
{
  dc,
  logos-core-nim,
  logos-storage-mobile,
  logos-delivery-mobile,
  logos-rln-mobile,
  openmetrics-mobile,
}:
let
  system = "aarch64-darwin";
  inherit (dc) pkgs lib nim common lcnCommon deps demoModuleSrc demoTools refuse moduleLists;
  mobileAudit = common.packages.${system}.mobile-audit;

  buildRuntime = logos-core-nim.apps.${system}.build-ios-runtime.program;
  buildStorage = logos-storage-mobile.apps.${system}.build-ios-storage-module.program;
  buildDelivery = logos-delivery-mobile.apps.${system}.ios-delivery-module.program;
  buildRln = logos-rln-mobile.apps.${system}.build-ios-rln-module.program;
  buildOpenmetrics = openmetrics-mobile.apps.${system}.build-ios-openmetrics-module.program;

  kit =
    pkgs.runCommand "lcn-m27-demo-ios-kit"
      {
        nativeBuildInputs = [ lcnCommon ];
      }
      ''
        mkdir -p $out/lists $out/gen $out/c $out/ios
        cp -r ${demoModuleSrc} $out/src
        chmod -R u+w $out/src

        # Locked Nim dependencies in `nimble.paths` (matching core's build-ios-runtime).
        echo '--noNimblePath' > $out/src/nimble.paths
        while read -r src; do
          srcDir=$(sed -nE 's/^[[:space:]]*srcDir[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p' \
            "$src"/*.nimble | head -1)
          echo "--path:\"$src''${srcDir:+/$srcDir}\"" >> $out/src/nimble.paths
        done <<'EOF'
        ${lib.concatMapStringsSep "\n" (d: "${d.src}") (lib.attrValues deps)}
        EOF

        # Mach-O export lists for static-table generation and G106 isolation checks.
        cp ${moduleLists.demo_module.darwin} $out/lists/demo_module.exports
        cp ${demoModuleSrc}/link/link.exports $out/lists/demo_module_link.exports
        cp ${moduleLists.storage_module.darwin} $out/lists/storage_module.exports
        cp ${moduleLists.delivery_module.darwin} $out/lists/delivery_module.exports
        cp ${moduleLists.rln_module.darwin} $out/lists/rln_module.exports
        cp ${moduleLists.openmetrics_module.darwin} $out/lists/openmetrics_module.exp

        for l in demo_module.exports storage_module.exports delivery_module.exports rln_module.exports openmetrics_module.exp; do
          lcn-common static-table --out:$out/gen --module:''${l%.*} $out/lists/$l
        done

        lcn-common logos-runtime --out:$out/gen
        lcn-common logos-types --out:$out/gen
        sed -nE 's/^logos_result_t (logos_runtime_[a-z_]+)\(.*/_\1/p' $out/gen/logos_runtime.h \
          | sort -u > $out/lists/runtime.exports

        cp ${../demo/demo_host.h} $out/c/demo_host.h
        cp ${../demo/demo_host.c} $out/c/demo_host.c
        cp ${../demo/ios/DemoApp.swift} $out/ios/DemoApp.swift
        cp ${../demo/ios/DemoBridge.h} $out/ios/DemoBridge.h
        cp ${../demo/ios/Info.plist} $out/ios/Info.plist
      '';

  buildIosDemo = pkgs.writeShellApplication {
    name = "build-ios-demo";
    runtimeInputs = [
      nim
      mobileAudit
      pkgs.coreutils
      pkgs.gnused
      pkgs.gnugrep
      pkgs.gawk
      pkgs.diffutils
      pkgs.findutils
      pkgs.jq
      pkgs.python3
      dc.logosd
    ];
    text = ''
      kit=${kit}
      demoTools=${demoTools}
      logosctlBin=${dc.logosctl}/bin/logosctl
      moduleHost=${dc.logosd}/libexec/logos-core/logos-module-host
      storagePkg=${dc.storageDesktop}
      deliveryPkg=${dc.deliveryDesktop}
      rlnPkg=${dc.rlnDesktop}
      openmetricsPkg=${dc.openmetricsDesktop}
      fetchCddl=${dc.fetchCddl}
      metricsCddl=${dc.metricsCddl}
      buildRuntime=${buildRuntime}
      buildStorage=${buildStorage}
      buildDelivery=${buildDelivery}
      buildRln=${buildRln}
      buildOpenmetrics=${buildOpenmetrics}
      refuse=(${refuse})
      ${builtins.readFile ../demo/run-demo-ios.sh}
    '';
    meta.description = "Build the M2.7 iOS Swift demo app with Xcode and run full §5 acceptance on iOS Simulator";
  };
in
{
  packages = {
    demo-ios-kit = kit;
    build-ios-demo = buildIosDemo;
  };
  apps.build-ios-demo = {
    type = "app";
    program = lib.getExe buildIosDemo;
    inherit (buildIosDemo) meta;
  };
}
