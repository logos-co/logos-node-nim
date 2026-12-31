{
  description = "lcn-node: one-command 7-module Logos Core node (Storage, LEZ RLN, RLN, Membership Alloc, Delivery, Blockchain, OpenMetrics) under logosd";

  inputs = {
    logos-sdk-common.url = "github:logos-co/logos-sdk-common/c38d1503e55884950caa6f3179025ba713ceba78";
    logos-sdk-nim = {
      url = "github:logos-co/logos-sdk-nim/94f9b51d386a643eddf3bb21e02c68749eff07f4";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
    };
    logos-core-nim = {
      url = "github:logos-co/logos-core-nim/2a7994a6f2f0731891ff75cbc48d6e01d647edf9";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
      inputs.logos-sdk-nim.follows = "logos-sdk-nim";
    };
    # Core's guide for a standalone app, for the checks in guide/. Only the text is read from it: logosd's lock holds a
    # core from before the guide, and nothing here is built from this one. It can go when logosd's lock has the guide.
    logos-core-guide = {
      url = "github:logos-co/logos-core-nim/030af9179a69eb003049536bdc3e6a0c503600ef";
      flake = false;
    };
    logosd-nim = {
      url = "github:logos-co/logosd-nim/81364561e3e7f023eb200518719ea834b370c185";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
      inputs.logos-sdk-nim.follows = "logos-sdk-nim";
      inputs.logos-core-nim.follows = "logos-core-nim";
    };
    logos-sdk-rust = {
      url = "github:logos-co/logos-sdk-rust/95a4dfdb97e6a759b0fbe6dc437478e25f92b935";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
      inputs.logos-sdk-nim.follows = "logos-sdk-nim";
      inputs.logosd-nim.follows = "logosd-nim";
    };
    logos-sdk-cpp = {
      url = "github:logos-co/logos-sdk-cpp/f89ae02fec5881d21b38a349b711fd563779305e";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
    };
    nixpkgs.follows = "logos-sdk-common/nixpkgs";

    logos-storage-nim = {
      url = "github:dlipicar/logos-storage-nim/logos-core-module?dir=logos_module";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
      inputs.logos-sdk-nim.follows = "logos-sdk-nim";
    };
    logos-lez-rln = {
      url = "github:dlipicar/logos-rln-modules/logos-core-module?dir=logos-lez-rln-module/logos_module";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
      inputs.logos-sdk-nim.follows = "logos-sdk-nim";
      inputs.logos-core-nim.follows = "logos-core-nim";
      inputs.logosd-nim.follows = "logosd-nim";
      inputs.logos-sdk-rust.follows = "logos-sdk-rust";
    };
    logos-rln = {
      url = "github:dlipicar/logos-rln-modules/logos-core-module?dir=logos-rln-module/logos_module";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
      inputs.logos-sdk-nim.follows = "logos-sdk-nim";
      inputs.logos-core-nim.follows = "logos-core-nim";
      inputs.logosd-nim.follows = "logosd-nim";
      inputs.logos-sdk-rust.follows = "logos-sdk-rust";
    };
    logos-membership-allocation-client = {
      url = "github:dlipicar/logos-membership-allocation-client-module/logos-core-module?dir=logos_module";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
      inputs.logos-sdk-nim.follows = "logos-sdk-nim";
      inputs.logos-core-nim.follows = "logos-core-nim";
      inputs.logosd-nim.follows = "logosd-nim";
      inputs.logos-sdk-rust.follows = "logos-sdk-rust";
    };
    logos-delivery = {
      url = "github:dlipicar/logos-delivery/logos-core-module?dir=logos_module";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
      inputs.logos-sdk-nim.follows = "logos-sdk-nim";
    };
    logos-blockchain = {
      url = "github:dlipicar/logos-blockchain/lcn/blockchain-module";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
      inputs.logos-sdk-nim.follows = "logos-sdk-nim";
      inputs.logos-core-nim.follows = "logos-core-nim";
      inputs.logosd-nim.follows = "logosd-nim";
      inputs.logos-sdk-rust.follows = "logos-sdk-rust";
    };
    logos-openmetrics = {
      url = "github:dlipicar/openmetrics-module/logos-core-module?dir=logos_module";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
      inputs.logos-sdk-cpp.follows = "logos-sdk-cpp";
      inputs.logos-core-nim.follows = "logos-core-nim";
      inputs.logos-sdk-nim.follows = "logos-sdk-nim";
      inputs.logosd-nim.follows = "logosd-nim";
    };
    logos-chat = {
      url = "github:dlipicar/logos-chat-module/logos-core-nim";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
      inputs.logos-sdk-rust.follows = "logos-sdk-rust";
    };
    logos-membership-allocation = {
      url = "github:dlipicar/logos-membership-allocation-module/logos-core-module?dir=logos_module";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
      inputs.logos-sdk-nim.follows = "logos-sdk-nim";
      inputs.logos-core-nim.follows = "logos-core-nim";
      inputs.logosd-nim.follows = "logosd-nim";
      inputs.logos-sdk-rust.follows = "logos-sdk-rust";
    };
    logos-lez-core = {
      url = "github:dlipicar/logos-execution-zone-module/logos-core-module?dir=logos_module";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
      inputs.logos-sdk-cpp.follows = "logos-sdk-cpp";
      inputs.logos-sdk-nim.follows = "logos-sdk-nim";
      inputs.logos-core-nim.follows = "logos-core-nim";
      inputs.logosd-nim.follows = "logosd-nim";
    };
    logos-lez-indexer = {
      url = "github:dlipicar/lez-indexer-module/logos-core-module?dir=logos_module";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
      inputs.logos-sdk-cpp.follows = "logos-sdk-cpp";
      inputs.logos-sdk-nim.follows = "logos-sdk-nim";
      inputs.logos-core-nim.follows = "logos-core-nim";
      inputs.logosd-nim.follows = "logosd-nim";
      inputs.logos-sdk-rust.follows = "logos-sdk-rust";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      logos-sdk-common,
      logos-sdk-nim,
      logos-core-nim,
      logos-core-guide,
      logosd-nim,
      logos-sdk-rust,
      logos-sdk-cpp,
      logos-storage-nim,
      logos-lez-rln,
      logos-rln,
      logos-membership-allocation-client,
      logos-delivery,
      logos-blockchain,
      logos-openmetrics,
      logos-chat,
      logos-membership-allocation,
      logos-lez-core,
      logos-lez-indexer,
    }:
    let
      lib = nixpkgs.lib;
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      forAllSystems = f: lib.genAttrs systems f;

      # Verify every module and SDK/core/daemon input shares one SDK and daemon build.
      # A missed `follows` is only a warning in Nix, so assert it at evaluation time.
      oneSdk =
        depName: expected: ownerName: owner:
        lib.assertMsg (owner.inputs.${depName}.outPath == expected.outPath)
          "${ownerName} is not built over lcn-node's ${depName}: its `follows` did not apply";

      sdkChecks = [
        (oneSdk "logos-sdk-common" logos-sdk-common "logos-sdk-nim" logos-sdk-nim)
        (oneSdk "logos-sdk-common" logos-sdk-common "logos-core-nim" logos-core-nim)
        (oneSdk "logos-sdk-nim" logos-sdk-nim "logos-core-nim" logos-core-nim)
        (oneSdk "logos-sdk-common" logos-sdk-common "logosd-nim" logosd-nim)
        (oneSdk "logos-sdk-nim" logos-sdk-nim "logosd-nim" logosd-nim)
        (oneSdk "logos-core-nim" logos-core-nim "logosd-nim" logosd-nim)
        (oneSdk "logos-sdk-common" logos-sdk-common "logos-sdk-rust" logos-sdk-rust)
        (oneSdk "logos-sdk-nim" logos-sdk-nim "logos-sdk-rust" logos-sdk-rust)
        (oneSdk "logosd-nim" logosd-nim "logos-sdk-rust" logos-sdk-rust)
        (oneSdk "logos-sdk-common" logos-sdk-common "logos-sdk-cpp" logos-sdk-cpp)
        (oneSdk "logos-sdk-common" logos-sdk-common "logos-storage-nim" logos-storage-nim)
        (oneSdk "logos-sdk-nim" logos-sdk-nim "logos-storage-nim" logos-storage-nim)
        (oneSdk "logos-sdk-common" logos-sdk-common "logos-lez-rln" logos-lez-rln)
        (oneSdk "logos-sdk-nim" logos-sdk-nim "logos-lez-rln" logos-lez-rln)
        (oneSdk "logos-sdk-rust" logos-sdk-rust "logos-lez-rln" logos-lez-rln)
        (oneSdk "logos-sdk-common" logos-sdk-common "logos-rln" logos-rln)
        (oneSdk "logos-sdk-nim" logos-sdk-nim "logos-rln" logos-rln)
        (oneSdk "logos-sdk-rust" logos-sdk-rust "logos-rln" logos-rln)
        (oneSdk "logos-sdk-common" logos-sdk-common "logos-membership-allocation-client"
          logos-membership-allocation-client
        )
        (oneSdk "logos-sdk-nim" logos-sdk-nim "logos-membership-allocation-client"
          logos-membership-allocation-client
        )
        (oneSdk "logos-core-nim" logos-core-nim "logos-membership-allocation-client"
          logos-membership-allocation-client
        )
        (oneSdk "logosd-nim" logosd-nim "logos-membership-allocation-client"
          logos-membership-allocation-client
        )
        (oneSdk "logos-sdk-rust" logos-sdk-rust "logos-membership-allocation-client"
          logos-membership-allocation-client
        )
        (oneSdk "logos-sdk-common" logos-sdk-common "logos-delivery" logos-delivery)
        (oneSdk "logos-sdk-nim" logos-sdk-nim "logos-delivery" logos-delivery)
        (oneSdk "logos-sdk-common" logos-sdk-common "logos-blockchain" logos-blockchain)
        (oneSdk "logos-sdk-nim" logos-sdk-nim "logos-blockchain" logos-blockchain)
        (oneSdk "logos-core-nim" logos-core-nim "logos-blockchain" logos-blockchain)
        (oneSdk "logosd-nim" logosd-nim "logos-blockchain" logos-blockchain)
        (oneSdk "logos-sdk-rust" logos-sdk-rust "logos-blockchain" logos-blockchain)
        (oneSdk "logos-sdk-common" logos-sdk-common "logos-openmetrics" logos-openmetrics)
        (oneSdk "logos-sdk-cpp" logos-sdk-cpp "logos-openmetrics" logos-openmetrics)
        (oneSdk "logos-core-nim" logos-core-nim "logos-openmetrics" logos-openmetrics)
        (oneSdk "logosd-nim" logosd-nim "logos-openmetrics" logos-openmetrics)
        (oneSdk "logos-sdk-common" logos-sdk-common "logos-chat" logos-chat)
        (oneSdk "logos-sdk-rust" logos-sdk-rust "logos-chat" logos-chat)
        (oneSdk "logos-sdk-common" logos-sdk-common "logos-membership-allocation"
          logos-membership-allocation
        )
        (oneSdk "logos-sdk-nim" logos-sdk-nim "logos-membership-allocation"
          logos-membership-allocation
        )
        (oneSdk "logos-core-nim" logos-core-nim "logos-membership-allocation"
          logos-membership-allocation
        )
        (oneSdk "logosd-nim" logosd-nim "logos-membership-allocation"
          logos-membership-allocation
        )
        (oneSdk "logos-sdk-rust" logos-sdk-rust "logos-membership-allocation"
          logos-membership-allocation
        )
        (oneSdk "logos-sdk-common" logos-sdk-common "logos-lez-core" logos-lez-core)
        (oneSdk "logos-sdk-cpp" logos-sdk-cpp "logos-lez-core" logos-lez-core)
        (oneSdk "logos-sdk-nim" logos-sdk-nim "logos-lez-core" logos-lez-core)
        (oneSdk "logos-core-nim" logos-core-nim "logos-lez-core" logos-lez-core)
        (oneSdk "logosd-nim" logosd-nim "logos-lez-core" logos-lez-core)
        (oneSdk "logos-sdk-common" logos-sdk-common "logos-lez-indexer" logos-lez-indexer)
        (oneSdk "logos-sdk-cpp" logos-sdk-cpp "logos-lez-indexer" logos-lez-indexer)
        (oneSdk "logos-sdk-nim" logos-sdk-nim "logos-lez-indexer" logos-lez-indexer)
        (oneSdk "logos-core-nim" logos-core-nim "logos-lez-indexer" logos-lez-indexer)
        (oneSdk "logosd-nim" logosd-nim "logos-lez-indexer" logos-lez-indexer)
        (oneSdk "logos-sdk-rust" logos-sdk-rust "logos-lez-indexer" logos-lez-indexer)
      ];

      packagesBySystem = forAllSystems (
        system:
        import ./nix/node-packages.nix {
          inherit
            system
            logos-sdk-common
            logos-sdk-nim
            logos-core-nim
            logosd-nim
            logos-storage-nim
            logos-lez-rln
            logos-rln
            logos-membership-allocation-client
            logos-delivery
            logos-blockchain
            logos-openmetrics
            logos-chat
            logos-membership-allocation
            logos-lez-core
            logos-lez-indexer
            ;
        }
      );
    in
    assert builtins.all (x: x) sdkChecks;
    {
      packages = packagesBySystem;

      apps = forAllSystems (
        system:
        let
          p = packagesBySystem.${system};
        in
        {
          default = {
            type = "app";
            program = "${p.lcn-node}/bin/lcn-node";
            meta.description = "Run a 7-module Logos Core devnet or Testnet v0.4 node under logosd";
          };
          logosctl = {
            type = "app";
            program = "${p.logosctl}/bin/logosctl";
            meta.description = "Logos Core daemon CLI (logosctl)";
          };
          lcn-pkg = {
            type = "app";
            program = "${p.lcn-pkg}/bin/lcn-pkg";
            meta.description = "Logos Core LGX package producer & verification CLI (lcn-pkg)";
          };
          lcn-pack = {
            type = "app";
            program = "${p.lcn-pack}/bin/lcn-pack";
            meta.description = "Stage/pack node modules and build packaged-node daemon configs";
          };
          pack-all = {
            type = "app";
            program = "${p.pack-all}/bin/pack-all";
            meta.description = "Package all 10 non-Storage Logos Core modules into signed .lgx archives";
          };
        }
      );

      checks = forAllSystems (
        system:
        let
          pkgs = (logos-sdk-nim.lib.forSystem system).pkgs;
        in
        import ./nix/checks.nix {
          inherit pkgs;
          packages = packagesBySystem.${system};
        }
        // {
          # Mobile plan M2.1: a Rust and a C++ module realized direct_static through
          # `lcn-common static-table`'s tables, with no dlopen or dlsym.
          static-table = import ./nix/static-table.nix {
            inherit pkgs;
            lcnCommon = logos-sdk-common.packages.${system}.lcn-common;
            liblogosRuntime = logos-core-nim.packages.${system}.liblogos-runtime;
            rustBuilt = logos-sdk-rust.packages.${system}.default;
            rustRendered = logos-sdk-rust.packages.${system}.rendered;
            cppModule = logos-sdk-cpp.packages.${system}.c6-template-module;
            logosSdkCpp = logos-sdk-cpp.packages.${system}.logos-sdk-cpp;
            greeterContract = "${logos-sdk-cpp}/template/contracts/greeter_module.cddl";
          };
        }
        # `guide-examples` and `guide-rows`
        // import ./guide {
          inherit system;
          inputs = {
            inherit
              nixpkgs
              logos-sdk-common
              logos-sdk-nim
              logos-core-nim
              logos-core-guide
              logosd-nim
              logos-sdk-rust
              logos-sdk-cpp
              ;
          };
        }
      );
    };
}
