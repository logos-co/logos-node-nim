# Shared Nix helpers for M2.7 mobile demo apps (Android APK and iOS Swift App).
# Builds host-side tools (`demo-config`, `demo-peer-config`) and prepares `demo_module`'s
# generated sources (`lcn-gen calls` for storage, delivery, rln, openmetrics; `lcn-gen kit`
# for demo_module; linker export lists allowing `lcn_demo_run` beyond the module ABI).
{
  system,
  lcn-node,
  logos-core-nim,
  logos-storage-mobile,
  logos-delivery-mobile,
  logos-rln-mobile,
  openmetrics-mobile,
}:
let
  i = lcn-node.inputs;
  t = i.logos-sdk-nim.lib.forSystem system;
  inherit (t) pkgs nim;
  lib = pkgs.lib;

  common = i.logos-sdk-common;
  lcnCommon = common.packages.${system}.lcn-common;
  lcnGen = i.logos-sdk-nim.packages.${system}.lcn-gen;
  node = lcn-node.packages.${system};

  # Desktop packages for host peer logosd + module contracts/config declarations.
  storageDesktop = logos-storage-mobile.packages.${system}.storage-module;
  deliveryDesktop = logos-delivery-mobile.packages.${system}.delivery-module;
  rlnDesktop = logos-rln-mobile.packages.${system}.rln-module;
  openmetricsDesktop = openmetrics-mobile.packages.${system}.openmetrics-module;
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

  demoNimSrc = lib.fileset.toSource {
    root = ../demo;
    fileset = lib.fileset.fileFilter (f: f.hasExt "nim") ../demo;
  };

  # Pre-generated demo_module source tree (with lcn-gen calls, lcn-gen kit, link.map, link.exports)
  # shared identically by Android and iOS builds.
  demoModuleSrc = pkgs.runCommand "lcn-m27-demo-module-src" {
    nativeBuildInputs = [
      lcnGen
      lcnCommon
    ];
  } ''
    mkdir -p $out/gen $out/link
    cp ${demoNimSrc}/*.nim $out/
    lcn-gen calls --out:$out/gen --interface:${fetchCddl} --interface:${metricsCddl} \
      ${storageDesktop}/storage_module.cddl
    lcn-gen calls --out:$out/gen --interface:${metricsCddl} \
      ${deliveryDesktop}/delivery_module.cddl
    lcn-gen calls --out:$out/gen ${rlnDesktop}/rln_module.cddl
    lcn-gen calls --out:$out/gen ${openmetricsDesktop}/openmetrics_module.cddl
    lcn-gen kit --module:demo_module --out:$out/gen

    # Linker export lists: demo_module's ABI + one host entry point `lcn_demo_run`.
    cp $out/gen/demo_module_kit.exports $out/link/link.exports
    echo _lcn_demo_run >> $out/link/link.exports
    awk '{ print } /^  global:$/ { print "    lcn_demo_run;" }' \
      $out/gen/demo_module_kit.map > $out/link/link.map
    grep -q lcn_demo_run $out/link/link.map

    # Check exported callback entry-point hygiene (kitEnter/bindingEnter first).
    lcn-common lint-callbacks $out/demo_module.nim $out/demo_delivery.nim
  '';

  # Host-side config generators built against the exact same logos-core-nim revision as Runtime (G955).
  demoTools = nimDerivation {
    pname = "lcn-m27-demo-tools";
    version = "0.1.0";
    src = demoNimSrc;
    buildPhase = ''
      runHook preBuild
      paths=$(sed -n 's/^--path:"\(.*\)"$/--path:\1/p' nimble.paths)
      common="--hints:off --mm:orc -d:release --noNimblePath $paths"
      mkdir -p build
      nim c $common --nimcache:$TMPDIR/nc-cfg -o:build/demo-config demo_config.nim
      nim c $common --path:${i.logosd-nim} --path:${lcn-node}/src \
        --nimcache:$TMPDIR/nc-peer -o:build/demo-peer-config demo_peer_config.nim
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      install -Dm755 build/demo-config $out/bin/demo-config
      install -Dm755 build/demo-peer-config $out/bin/demo-peer-config
      install -Dm755 ${../demo/gen_seed_file.py} $out/bin/gen-seed-file
      runHook postInstall
    '';
  };

  # What a library on a phone must not call (G900's list).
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

  # Linker export lists for the 4 production modules (both ELF .map and Mach-O .exports/.exp).
  moduleLists = {
    storage_module = {
      linux = "${logos-storage-mobile}/generated/storage_module_kit.map";
      darwin = "${logos-storage-mobile}/generated/storage_module_kit.exports";
    };
    delivery_module = {
      linux = "${logos-delivery-mobile}/generated/delivery_module_kit.map";
      darwin = "${logos-delivery-mobile}/generated/delivery_module_kit.exports";
    };
    rln_module = {
      linux = "${rlnDesktop}/rln_module.map";
      darwin = "${rlnDesktop}/rln_module.exports";
    };
    openmetrics_module = {
      linux = "${openmetricsDesktop.generated}/openmetrics_module.map";
      darwin = "${openmetricsDesktop.generated}/openmetrics_module.exp";
    };
    demo_module = {
      linux = "${demoModuleSrc}/gen/demo_module_kit.map";
      darwin = "${demoModuleSrc}/gen/demo_module_kit.exports";
    };
  };
in
{
  inherit
    pkgs
    lib
    nim
    i
    common
    lcnCommon
    lcnGen
    deps
    nimDerivation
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
}
