# `own-rules-reader` (docs/OWN-RULES-READER.md): for this repository, and for one that takes it as an
# input with `flake = false`. It needs nothing else of lcn-node.
#
#   import "${lcn-node}/nix/own-rules-reader.nix" { inherit system logosd-nim; }
#
# It is built against the logosd that the caller locks: `ownrules.nim` ends the build when that logosd's
# `logosctl` has an option or a flag of a rule that it does not know. `passthru.check` runs its cases.
{
  system,
  # logosd's flake. Its inputs have the SDK's tools, and the common, SDK and core that it is built with.
  logosd-nim,
}:
let
  inherit (logosd-nim.inputs) logos-sdk-common logos-sdk-nim logos-core-nim;
  t = logos-sdk-nim.lib.forSystem system;
  inherit (t) pkgs nim;
  inherit (pkgs) lib;
  inherit (logosd-nim.packages.${system}) logosd logosctl;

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

  reader = t.mkNimDerivation { inherit nim deps; } {
    pname = "own-rules-reader";
    version = "1"; # the form's number
    src = lib.fileset.toSource {
      root = ./..;
      fileset = lib.fileset.unions [
        ../src/ownrules.nim
        ../src/own_rules_reader.nim
      ];
    };
    buildPhase = ''
      runHook preBuild
      paths=$(sed -n 's/^--path:"\(.*\)"$/--path:\1/p' nimble.paths)
      mkdir -p build/logosd
      # A copy: messages of failed assertions have the path, and with one in the store the program would
      # take logosd's source along into a bundle.
      cp -r ${logosd-nim}/logos_daemon build/logosd/
      nim c --hints:off --mm:orc -d:release --noNimblePath $paths \
        --path:build/logosd \
        --nimcache:$TMPDIR/nimcache -o:build/own-rules-reader src/own_rules_reader.nim
      runHook postBuild
    '';
    installPhase = ''
      install -Dm755 build/own-rules-reader $out/bin/own-rules-reader
    '';
    passthru = { inherit check; };
    meta.mainProgram = "own-rules-reader";
  };

  # The cases, each command run with the same logosd's `logosctl`, and a contract's file of logosd's own.
  check =
    pkgs.runCommand "own-rules-reader-check"
      {
        nativeBuildInputs = [ pkgs.python3 ];
      }
      ''
        cp ${../tests/own_rules_check.py} own_rules_check.py
        cp ${../tests/own_rules_cases.json} own_rules_cases.json
        python3 own_rules_check.py ${lib.getExe reader} --logosctl ${lib.getExe logosctl} \
          --contract ${logosd}/share/logos-core/lcn_local_store/lcn_local_store.lcnbd | tee "$out"
      '';
in
reader
