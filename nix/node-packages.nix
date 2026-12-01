{
  system,
  logos-sdk-common,
  logos-sdk-nim,
  logos-core-nim,
  logosd-nim,
  logos-storage-nim,
  logos-lez-rln,
  logos-rln,
  logos-delivery,
  logos-blockchain,
}:
let
  t = logos-sdk-nim.lib.forSystem system;
  inherit (t) pkgs nim;
  lib = pkgs.lib;

  deps = logos-sdk-nim.lib.mkDeps {
    inherit pkgs;
    lockFile = "${logosd-nim}/nimble.lock";
    hashesFile = "${logosd-nim}/nix/nimble-deps.json";
    overrides = {
      logos_sdk_common = logos-sdk-common;
      logos_sdk = logos-sdk-nim;
      logos_core = logos-core-nim;
    };
  };
  nimDerivation = t.mkNimDerivation { inherit nim deps; };

  logosd = logosd-nim.packages.${system}.logosd;
  logosctl = logosd-nim.packages.${system}.logosctl;
  lcn-pkg = logos-core-nim.packages.${system}.lcn-pkg;
  logos-module-host = logos-core-nim.packages.${system}.logos-module-host;
  logos-remote = logos-core-nim.packages.${system}.logos-remote;
  storage-module = logos-storage-nim.packages.${system}.storage-module;
  lez-rln-module = logos-lez-rln.packages.${system}.lez-rln-module;
  rln-module = logos-rln.packages.${system}.rln-module;
  delivery-module = logos-delivery.packages.${system}.delivery-module;
  blockchain-module = logos-blockchain.packages.${system}.blockchain-module;

  blockchainDeployment = "${logos-blockchain}/logos_module/fixtures/standalone-deployment-flat.yaml";
  blockchainStandaloneCfg = "${logos-blockchain}/nodes/node/standalone-node-config.yaml";
  storageFetchCddl = "${logos-sdk-common}/logos_sdk_common/contracts/lcn_storage_fetch.cddl";

  nimProgram =
    {
      pname,
      main,
      output,
      nativeBuildInputs ? [ ],
      installPhase,
    }:
    nimDerivation {
      inherit pname nativeBuildInputs installPhase;
      version = "0.4.0";
      src = lib.fileset.toSource {
        root = ./..;
        fileset = lib.fileset.unions [
          ../src/nodelib.nim
          ../src/${main}.nim
        ];
      };
      buildPhase = ''
        runHook preBuild
        paths=$(sed -n 's/^--path:"\(.*\)"$/--path:\1/p' nimble.paths)
        mkdir -p build
        nim c --hints:off --mm:orc -d:release --noNimblePath $paths \
          --path:${logosd-nim} \
          --nimcache:$TMPDIR/nimcache -o:build/${output} src/${main}.nim
        runHook postBuild
      '';
      meta.mainProgram = output;
    };

  lcn-keygen = nimProgram {
    pname = "lcn-keygen";
    main = "keygen";
    output = "lcn-keygen";
    installPhase = ''
      install -Dm755 build/lcn-keygen $out/bin/lcn-keygen
    '';
  };

  lcn-pack = nimProgram {
    pname = "lcn-pack";
    main = "pack";
    output = "lcn-pack";
    nativeBuildInputs = [ pkgs.makeWrapper ];
    installPhase = ''
      install -Dm755 build/lcn-pack $out/libexec/lcn-pack
      makeWrapper $out/libexec/lcn-pack $out/bin/lcn-pack \
        --set-default LCN_NODE_MODULE_HOST ${logosd}/libexec/logos-core/logos-module-host \
        --set LCN_NODE_STORAGE_MODULE ${storage-module} \
        --set LCN_NODE_LEZ_RLN_MODULE ${lez-rln-module} \
        --set LCN_NODE_RLN_MODULE ${rln-module} \
        --set LCN_NODE_DELIVERY_MODULE ${delivery-module} \
        --set LCN_NODE_STORAGE_FETCH_CDDL ${storageFetchCddl}
    '';
  };

  lcn-node = nimProgram {
    pname = "lcn-node";
    main = "lcn_node";
    output = "lcn-node";
    nativeBuildInputs = [ pkgs.makeWrapper ];
    installPhase = ''
      install -Dm755 build/lcn-node $out/libexec/lcn-node
      makeWrapper $out/libexec/lcn-node $out/bin/lcn-node \
        --set LCN_NODE_LOGOSD ${logosd}/bin/logosd \
        --set LCN_NODE_LOGOSCTL ${logosctl}/bin/logosctl \
        --set LCN_NODE_KEYGEN ${lcn-keygen}/bin/lcn-keygen \
        --set-default LCN_NODE_MODULE_HOST ${logosd}/libexec/logos-core/logos-module-host \
        --set LCN_NODE_STORAGE_MODULE ${storage-module} \
        --set LCN_NODE_LEZ_RLN_MODULE ${lez-rln-module} \
        --set LCN_NODE_RLN_MODULE ${rln-module} \
        --set LCN_NODE_DELIVERY_MODULE ${delivery-module} \
        --set LCN_NODE_BLOCKCHAIN_MODULE ${blockchain-module} \
        --set LCN_NODE_BLOCKCHAIN_DEPLOYMENT ${blockchainDeployment} \
        --set LCN_NODE_BLOCKCHAIN_STANDALONE_CFG ${blockchainStandaloneCfg} \
        --set LCN_NODE_STORAGE_FETCH_CDDL ${storageFetchCddl}
    '';
  };
in
{
  default = lcn-node;
  inherit
    lcn-node
    lcn-keygen
    lcn-pack
    lcn-pkg
    logosd
    logosctl
    logos-module-host
    logos-remote
    storage-module
    lez-rln-module
    rln-module
    delivery-module
    blockchain-module
    ;
}
