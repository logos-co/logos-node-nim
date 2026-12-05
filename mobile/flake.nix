# lcn-node/mobile: Logos Core on Android and iOS, a demo and not a supported product (mobile
# plan M2). Its outputs are its own: nothing here is in lcn-node's packages, its default package
# or its `nix flake check`. Its one input is lcn-node by address, and every SDK, core, daemon and
# module comes from lcn-node's own lock (`lcn-node.inputs`), so the two never disagree. A local
# branch is given only as `--override-input lcn-node git+file:///...?rev=...`; no local path
# enters this lock. The Android SDK and NDK come from logos-sdk-common's `android` outputs alone,
# where its licence is accepted (DECISIONS I46).
#
# M2.2, the early spike (README.md): `spike-desktop` (Linux, macOS), `spike-android-x86_64`
# and the app `spike-android` (x86_64 Linux, the emulator), the app `build-ios-spike`
# (aarch64-darwin, the host's Xcode, the simulator).
{
  description = "lcn-node/mobile: Logos Core on Android and iOS (a demo, not a supported product)";

  inputs = {
    lcn-node.url = "github:logos-co/logos-node-nim";
    nixpkgs.follows = "lcn-node/nixpkgs";
  };

  outputs =
    {
      self,
      nixpkgs,
      lcn-node,
    }:
    let
      lib = nixpkgs.lib;
      systems = [
        "x86_64-linux"
        "aarch64-darwin"
      ];
      spikeFor = system: import ./nix/spike.nix { inherit system lcn-node; };
    in
    {
      packages = lib.genAttrs systems (system: (spikeFor system).packages);
      apps = lib.genAttrs systems (system: (spikeFor system).apps);
    };
}
