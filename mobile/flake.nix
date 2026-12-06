# lcn-node/mobile: Logos Core on Android and iOS, a demo and not a supported product (mobile
# plan M2). Its outputs are its own: nothing here is in lcn-node's packages, its default package
# or its `nix flake check`. Every SDK, daemon and desktop module comes from lcn-node's own lock
# (`lcn-node.inputs`), while `logos-core-nim` is pinned to the C1 revision carrying
# `builtin_orchestrator` (G954-G956) for both the Runtime library and the config generators, so
# the generator and the library come from one core revision. The four M2.3-M2.6 phone module
# forks are pinned as GitHub addresses; no local path enters this lock. The Android SDK and NDK
# come from logos-sdk-common's `android` outputs alone, where its licence is accepted (DECISIONS I46).
#
# Outputs:
# - M2.2 + C1 Stage 2: `spike-desktop` (Linux, macOS), `spike-android-x86_64`, app `spike-android`
#   (x86_64 Linux), app `build-ios-spike` (aarch64-darwin).
# - M2.7 demo apps: `demo-tools` & `demo-module-src` (Linux, macOS); `demo-android-{x86_64,arm64}`
#   & app `demo-android` (x86_64 Linux); `demo-ios-kit`, `build-ios-demo` & app `build-ios-demo`
#   (aarch64-darwin).
{
  description = "lcn-node/mobile: Logos Core on Android and iOS (a demo, not a supported product)";

  inputs = {
    lcn-node.url = "github:logos-co/logos-node-nim";
    logos-core-nim = {
      url = "github:logos-co/logos-core-nim/78857917050cd22cae1ec54ec1dc1f1ce50d89d7";
      inputs.logos-sdk-common.follows = "lcn-node/logos-sdk-common";
      inputs.logos-sdk-nim.follows = "lcn-node/logos-sdk-nim";
    };
    logos-sdk-rust = {
      url = "github:logos-co/logos-sdk-rust/d2d9560e07e66a01df5603074b41fe67db8ba013";
      inputs.logos-sdk-common.follows = "lcn-node/logos-sdk-common";
      inputs.logos-sdk-nim.follows = "lcn-node/logos-sdk-nim";
      inputs.logosd-nim.follows = "lcn-node/logosd-nim";
    };
    logos-sdk-cpp = {
      url = "github:logos-co/logos-sdk-cpp/25e33c3eb0cb4cb97b3d798373dee7a791fa68ff";
      inputs.logos-sdk-common.follows = "lcn-node/logos-sdk-common";
    };
    logos-storage-mobile = {
      url = "github:dlipicar/logos-storage-nim/0f294a16256efaea2ad9e97015eb0efbba346fe1?dir=logos_module";
      inputs.logos-sdk-common.follows = "lcn-node/logos-sdk-common";
      inputs.logos-sdk-nim.follows = "lcn-node/logos-sdk-nim";
    };
    logos-delivery-mobile = {
      url = "github:dlipicar/logos-delivery/3a9c90abb62211ff7c400ee042d0558abf2e40e2?dir=logos_module";
      inputs.logos-sdk-common.follows = "lcn-node/logos-sdk-common";
      inputs.logos-sdk-nim.follows = "lcn-node/logos-sdk-nim";
    };
    logos-rln-mobile = {
      url = "github:dlipicar/logos-rln-modules/b6776afe52e1e184c8f08f39a47f84529dad2fd0?dir=logos-rln-module/logos_module";
      inputs.logos-sdk-common.follows = "lcn-node/logos-sdk-common";
      inputs.logos-sdk-nim.follows = "lcn-node/logos-sdk-nim";
      inputs.logos-core-nim.follows = "logos-core-nim";
      inputs.logosd-nim.follows = "lcn-node/logosd-nim";
      inputs.logos-sdk-rust.follows = "logos-sdk-rust";
    };
    openmetrics-mobile = {
      url = "github:dlipicar/openmetrics-module/17ac4ffde988a30eaaeb58fac7997c2b5d5b7d1d?dir=logos_module";
      inputs.logos-sdk-common.follows = "lcn-node/logos-sdk-common";
      inputs.logos-sdk-common-core.follows = "lcn-node/logos-sdk-common";
      inputs.logos-sdk-common-daemon.follows = "lcn-node/logos-sdk-common";
      inputs.logos-sdk-nim.follows = "lcn-node/logos-sdk-nim";
      inputs.logos-sdk-nim-core.follows = "lcn-node/logos-sdk-nim";
      inputs.logos-core-nim.follows = "logos-core-nim";
      inputs.logosd-nim.follows = "lcn-node/logosd-nim";
      inputs.logos-sdk-cpp.follows = "logos-sdk-cpp";
    };
    nixpkgs.follows = "lcn-node/nixpkgs";
  };

  outputs =
    {
      self,
      nixpkgs,
      lcn-node,
      logos-core-nim,
      logos-sdk-rust,
      logos-sdk-cpp,
      logos-storage-mobile,
      logos-delivery-mobile,
      logos-rln-mobile,
      openmetrics-mobile,
    }:
    let
      lib = nixpkgs.lib;
      systems = [
        "x86_64-linux"
        "aarch64-darwin"
      ];
      spikeFor = system: import ./nix/spike.nix { inherit system lcn-node logos-core-nim; };
      demoCommonFor =
        system:
        import ./nix/demo-common.nix {
          inherit
            system
            lcn-node
            logos-core-nim
            logos-storage-mobile
            logos-delivery-mobile
            logos-rln-mobile
            openmetrics-mobile
            ;
        };
      demoAndroidFor =
        system: dc:
        if system == "x86_64-linux" then
          import ./nix/demo-android.nix {
            inherit
              dc
              logos-core-nim
              logos-storage-mobile
              logos-delivery-mobile
              logos-rln-mobile
              openmetrics-mobile
              ;
          }
        else
          {
            packages = { };
            apps = { };
          };
      demoIosFor =
        system: dc:
        if system == "aarch64-darwin" then
          import ./nix/demo-ios.nix {
            inherit
              dc
              logos-core-nim
              logos-storage-mobile
              logos-delivery-mobile
              logos-rln-mobile
              openmetrics-mobile
              ;
          }
        else
          {
            packages = { };
            apps = { };
          };
    in
    {
      packages = lib.genAttrs systems (
        system:
        let
          dc = demoCommonFor system;
          da = demoAndroidFor system dc;
          di = demoIosFor system dc;
        in
        (spikeFor system).packages
        // {
          demo-tools = dc.demoTools;
          demo-module-src = dc.demoModuleSrc;
        }
        // da.packages
        // di.packages
      );
      apps = lib.genAttrs systems (
        system:
        let
          dc = demoCommonFor system;
          da = demoAndroidFor system dc;
          di = demoIosFor system dc;
        in
        (spikeFor system).apps // da.apps // di.apps
      );
    };
}
