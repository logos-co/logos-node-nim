# The rows of rows.cpp: a bridge that `mkLogosCppHostBridge` made, against the real Runtime and its real Capability
# Authority. The Runtime library, the configuration generator and `runtime_host.hpp` are the guide's.
{
  pkgs,
  inputs,
  guidePackages,
  guideSrc,
}:
let
  inherit (pkgs) lib;
  inherit (pkgs.stdenv.hostPlatform) system isDarwin;
  ext = pkgs.stdenv.hostPlatform.extensions.sharedLibrary;
  stdenv = if isDarwin then pkgs.llvmPackages_21.stdenv else pkgs.gcc15Stdenv;
  lcnCommon = inputs.logos-sdk-common.packages.${system}.lcn-common;
  sdk = inputs.logos-sdk-cpp.packages.${system}.logos-sdk-cpp;
  core = inputs.logos-core-nim.packages.${system};
  runtime = guidePackages.liblogos-runtime;

  generated = pkgs.runCommand "rows-generated" { nativeBuildInputs = [ lcnCommon sdk ]; } ''
    mkdir -p $out/desc $out/cpp
    lcn-common describe --out:$out/desc ${./probe_module.cddl}
    cp $out/desc/*_types.h $out/cpp/
    lcn-common logos-types --out:$out/cpp
    logos-cpp-gen render $out/desc/probe_module.lcnbd --out:$out/cpp
  '';

  probe = inputs.logos-sdk-cpp.lib.mkLogosCppModule {
    inherit system stdenv;
    pname = "probe-module";
    src = ./probe;
    moduleName = "probe_module";
    exportsFile = "${generated}/cpp/probe_module.${if isDarwin then "exp" else "map"}";
    descFile = "${generated}/desc/probe_module.lcnbd";
    placement = "direct";
    cmakeFlags = [ "-DLOGOS_GENERATED_DIR=${generated}/cpp" ];
  };

  bridgeWith =
    binding:
    inputs.logos-sdk-cpp.lib.mkLogosCppHostBridge {
      inherit system;
      moduleName = "rows_bridge"; # logos::host::RowsBridge
      bindings.probe = { description = "${generated}/desc/probe_module.lcnbd"; } // binding;
      runtimeControl = [
        "create_module"
        "list_modules"
        "set_provider_export"
        "start_module"
      ];
    };
  bridge = bridgeWith { };
  farBridge = bridgeWith { reach = "facade"; };

  # The rules for a bridge, and those for one that asks for a method less than the class in the program does.
  rules = pkgs.runCommand "rows-rules" { nativeBuildInputs = [ core.lcn-app-config ]; } ''
    mkdir -p $out
    lcn-app-config bridge ${bridge}/rows_bridge.bridge --instance:bridge --local:probe=probe --out:$out/full.cbor
    lcn-app-config bridge ${bridgeWith { methods = [ "bump" ]; }}/rows_bridge.bridge --instance:bridge \
      --local:probe=probe --out:$out/short.cbor
  '';

  programs = stdenv.mkDerivation {
    name = "rows-programs";
    dontUnpack = true;
    buildInputs = [ pkgs.openssl ];
    buildPhase = ''
      runHook preBuild
      flags="-O2 -Wall -Wextra -Wpedantic -Werror"
      program() { # NAME BRIDGE
        cc -std=c11 $flags -I$2/include -c $2/src/*.c -o $1.o
        c++ -std=c++20 $flags -pthread -I${sdk}/include -I$2/include -I${guideSrc}/host-app/src \
          ${./rows.cpp} $2/src/*.cpp $1.o -L${runtime}/lib -llogos_runtime -Wl,-rpath,${runtime}/lib -o $1
      }
      program rows ${bridge}
      program rows_far ${farBridge}

      # Only the header: the folder also has a file `version`, which would hide the C++ library's.
      cp ${inputs.logos-sdk-common}/logos_sdk_common/crypto/blake3/blake3.h .
      for f in blake3 blake3_dispatch blake3_portable; do
        cc -std=c11 -O2 -DBLAKE3_NO_SSE2 -DBLAKE3_NO_SSE41 -DBLAKE3_NO_AVX2 -DBLAKE3_NO_AVX512 -DBLAKE3_USE_NEON=0 \
          -c ${inputs.logos-sdk-common}/logos_sdk_common/crypto/blake3/$f.c
      done
      c++ -std=c++20 $flags -Wno-unused-function -I${sdk}/include -I${guidePackages.generated}/cpp -I${generated}/cpp \
        -I. -I${guideSrc}/host-app/src \
        ${./rows_config.cpp} blake3.o blake3_dispatch.o blake3_portable.o -lcrypto -o rows_config
      runHook postBuild
    '';
    installPhase = "install -Dm755 -t $out/bin rows rows_far rows_config";
  };
in
{
  bundle = pkgs.runCommand "rows-bundle" { } ''
    mkdir -p $out/bin $out/lib
    ln -s ${programs}/bin/* ${core.logos-module-host}/bin/logos-module-host ${core.lcn-app-config}/bin/lcn-app-config \
      $out/bin/
    ln -s ${farBridge}/rows_bridge.bridge $out/far.bridge
    ln -s ${probe}/lib/libprobe_module${ext} $out/lib/
    ln -s ${rules} $out/rules
  '';
}
