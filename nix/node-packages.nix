{
  system,
  logos-sdk-common,
  logos-sdk-nim,
  logos-core-nim,
  logosd-nim,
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
  membership-allocation-client-module =
    logos-membership-allocation-client.packages.${system}.membership-allocation-client-module;
  delivery-module = logos-delivery.packages.${system}.delivery-module;
  blockchain-module = logos-blockchain.packages.${system}.blockchain-module;
  openmetrics-module = logos-openmetrics.packages.${system}.openmetrics-module;
  chat-module = logos-chat.packages.${system}.chat_module;
  membership-allocation-module =
    logos-membership-allocation.packages.${system}.membership-allocation-module;
  lez-core-module = logos-lez-core.packages.${system}.lez-core;
  lez-indexer-module = logos-lez-indexer.packages.${system}.lez-indexer-module;

  blockchainDeployment = "${logos-blockchain}/logos_module/fixtures/standalone-deployment-flat.yaml";
  blockchainStandaloneCfg = "${logos-blockchain}/nodes/node/standalone-node-config.yaml";
  storageFetchCddl = "${logos-sdk-common}/logos_sdk_common/contracts/lcn_storage_fetch.cddl";
  metricsSourceCddl = "${logos-sdk-common}/logos_sdk_common/contracts/lcn_metrics_source.cddl";

  nimProgram =
    {
      pname,
      dir ? "src",
      main,
      output,
      extraSources ? [ ],
      nativeBuildInputs ? [ ],
      installPhase,
      passthru ? { },
    }:
    nimDerivation {
      inherit
        pname
        nativeBuildInputs
        installPhase
        passthru
        ;
      version = "0.5.0";
      src = lib.fileset.toSource {
        root = ./..;
        fileset = lib.fileset.unions (
          [
            ../src/nodelib.nim
            ../${dir}/${main}.nim
          ]
          ++ extraSources
        );
      };
      buildPhase = ''
        runHook preBuild
        paths=$(sed -n 's/^--path:"\(.*\)"$/--path:\1/p' nimble.paths)
        mkdir -p build
        nim c --hints:off --mm:orc -d:release --noNimblePath $paths \
          --path:${logosd-nim} \
          --nimcache:$TMPDIR/nimcache -o:build/${output} ${dir}/${main}.nim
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
        --set LCN_NODE_PKG_BIN ${lcn-pkg}/bin/lcn-pkg \
        --set-default LCN_NODE_MODULE_HOST ${logosd}/libexec/logos-core/logos-module-host \
        --set LCN_NODE_STORAGE_MODULE ${storage-module} \
        --set LCN_NODE_LEZ_RLN_MODULE ${lez-rln-module} \
        --set LCN_NODE_RLN_MODULE ${rln-module} \
        --set LCN_NODE_MEMBERSHIP_ALLOC_MODULE ${membership-allocation-client-module} \
        --set LCN_NODE_DELIVERY_MODULE ${delivery-module} \
        --set LCN_NODE_BLOCKCHAIN_MODULE ${blockchain-module} \
        --set LCN_NODE_OPENMETRICS_MODULE ${openmetrics-module} \
        --set LCN_NODE_CHAT_MODULE ${chat-module} \
        --set LCN_NODE_MEMBERSHIP_ALLOCATION_MODULE ${membership-allocation-module} \
        --set LCN_NODE_LEZ_CORE_MODULE ${lez-core-module} \
        --set LCN_NODE_LEZ_INDEXER_MODULE ${lez-indexer-module} \
        --set LCN_NODE_STORAGE_FETCH_CDDL ${storageFetchCddl} \
        --set LCN_NODE_METRICS_SOURCE_CDDL ${metricsSourceCddl}
    '';
  };

  pack-all = pkgs.writeShellApplication {
    name = "pack-all";
    meta.description = "Package all 10 non-Storage Logos Core modules into signed .lgx archives";
    text = ''
      exec "${lcn-pack}/bin/lcn-pack" pack-all "$@"
    '';
  };

  # tests/policy_check.nim: run by the flake check `policy`, not part of lcn-node.
  policy-check = nimProgram {
    pname = "lcn-node-policy-check";
    dir = "tests";
    main = "policy_check";
    output = "policy-check";
    extraSources = [
      ../src/ownchanges.nim
      ../src/ownrules.nim
    ];
    installPhase = ''
      install -Dm755 build/policy-check $out/bin/policy-check
    '';
  };

  # tests/own_changes_check.nim: run by the flake check `own-changes`, not part of lcn-node.
  own-changes-check = nimProgram {
    pname = "lcn-node-own-changes-check";
    dir = "tests";
    main = "own_changes_check";
    output = "own-changes-check";
    extraSources = [
      ../src/ownchanges.nim
      ../src/ownrules.nim
      ../src/ownsettings.nim
    ];
    installPhase = ''
      install -Dm755 build/own-changes-check $out/bin/own-changes-check
    '';
  };

  # The reader of config/own-changes as a program, for callers that are not written in Nim.
  own-rules-reader = import ./own-rules-reader.nix { inherit system logosd-nim; };

  lcn-node = nimProgram {
    pname = "lcn-node";
    main = "lcn_node";
    output = "lcn-node";
    extraSources = [
      ../src/ownchanges.nim
      ../src/ownrules.nim
      ../src/ownsettings.nim
    ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    passthru = { inherit policy-check own-changes-check; };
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
        --set LCN_NODE_MEMBERSHIP_ALLOC_MODULE ${membership-allocation-client-module} \
        --set LCN_NODE_DELIVERY_MODULE ${delivery-module} \
        --set LCN_NODE_BLOCKCHAIN_MODULE ${blockchain-module} \
        --set LCN_NODE_OPENMETRICS_MODULE ${openmetrics-module} \
        --set LCN_NODE_BLOCKCHAIN_DEPLOYMENT ${blockchainDeployment} \
        --set LCN_NODE_BLOCKCHAIN_STANDALONE_CFG ${blockchainStandaloneCfg} \
        --set LCN_NODE_STORAGE_FETCH_CDDL ${storageFetchCddl} \
        --set LCN_NODE_METRICS_SOURCE_CDDL ${metricsSourceCddl}
    '';
  };
in
{
  default = lcn-node;
  inherit
    lcn-node
    lcn-keygen
    lcn-pack
    pack-all
    lcn-pkg
    own-rules-reader
    logosd
    logosctl
    logos-module-host
    logos-remote
    storage-module
    lez-rln-module
    rln-module
    membership-allocation-client-module
    delivery-module
    blockchain-module
    openmetrics-module
    chat-module
    membership-allocation-module
    lez-core-module
    lez-indexer-module
    ;
}
