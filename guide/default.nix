# The guide for a standalone app, docs/STANDALONE-APP.md of `logos-core-guide`: its project is built and run from its own
# code blocks. `inputs` are lcn-node's, and take the place of the default branches that the guide's flake.nix
# names.
{ inputs, system }:
let
  inherit (inputs.nixpkgs) lib;
  # Two revisions of core in one lock drift apart unseen, so their sources are compared.
  source =
    core:
    builtins.path {
      name = "core-src";
      path = "${core}/src";
    };
  sameCore =
    lib.assertMsg (source inputs.logos-core-guide == source inputs.logos-core-nim)
      "the guide describes another core than the one this node builds: src/ of logos-core-guide and logos-core-nim differ";
  pkgs = inputs.nixpkgs.legacyPackages.${system};
  lcnCommon = inputs.logos-sdk-common.packages.${system}.lcn-common;
  lcnAppConfig = inputs.logos-core-nim.packages.${system}.lcn-app-config;

  guide = import ./sources.nix {
    inherit lib;
    text = builtins.unsafeDiscardStringContext (builtins.readFile "${inputs.logos-core-guide}/docs/STANDALONE-APP.md");
  };

  # The project's files as a derivation, and its flake with that in place of each `./FILE`: a flake that is read from a
  # string has no folder beside it, and one made by a build could only be read by building while evaluating.
  src = pkgs.runCommand "standalone-guide-sources" { } (
    lib.concatStrings (
      lib.mapAttrsToList (path: text: ''
        mkdir -p "$out/$(dirname ${lib.escapeShellArg path})"
        cp ${pkgs.writeText (baseNameOf path) text} $out/${lib.escapeShellArg path}
      '') guide.files
    )
  );
  packages =
    let
      files = lib.attrNames guide.files;
      places = lib.sort (a: b: lib.stringLength a > lib.stringLength b) (
        lib.unique (files ++ lib.filter (d: d != ".") (map dirOf files) ++ [ "cpp-tally" "host-app" ])
      );
      moved = lib.replaceStrings (map (p: "./${p}") places) (map (p: "(guideSrc + \"/${p}\")") places) guide.files."flake.nix";
      text = lib.throwIf (lib.hasInfix "./" moved) "the guide's flake.nix reads a file that is no block of the guide" moved;
      flake = import (builtins.toFile "standalone-guide-flake.nix" "{ guideSrc }:\n${text}") { guideSrc = src; };
    in
    (flake.outputs (inputs // { self = src; })).packages.${system};

  tools = pkgs.runCommand "standalone-guide-tools" { buildInputs = [ pkgs.python3 ]; } ''
    install -Dm755 ${./free_port.py} $out/bin/free-port
    install -Dm755 ${./same_rules.py} $out/bin/same-rules
    patchShebangs $out/bin
  '';

  # For the rules that the guide's generator writes by hand: the files from which `lcn-app-config` makes the same ones.
  # The app's bridge with counter_module behind a facade, and tally_module as if it were a bridge that calls `increment`.
  bridges = pkgs.runCommand "standalone-guide-bridges" { nativeBuildInputs = [ lcnCommon pkgs.python3 ]; } ''
    mkdir -p $out/near $out/far
    python3 - ${packages.app-bridge}/app_bridge.bridge $out/far/app_bridge.bridge <<'PY'
    import sys
    local, facade = b"\x65reach\x65local", b"\x65reach\x66facade"
    data = open(sys.argv[1], "rb").read()
    at = data.index(b"\x65alias\x67counter")
    assert data[at:].startswith(b"\x65alias\x67counter" + local), "the binding `counter` of app_bridge.bridge is not as it was"
    open(sys.argv[2], "wb").write(data[:at] + data[at:].replace(local, facade, 1))
    PY
    cp ${packages.generated}/desc/counter_module.lcnbd .
    for place in near=local far=facade; do
      lcn-common bridge --module:tally_module --out:$out/''${place%=*} \
        --bind:counter=counter_module.lcnbd,reach=''${place#*=},methods=increment,events=
    done
  '';

  rows = import ./rows {
    inherit pkgs inputs;
    guidePackages = packages;
    guideSrc = src;
  };
  check =
    name: passthru: nativeBuildInputs: command:
    assert sameCore;
    pkgs.runCommand name { inherit passthru nativeBuildInputs; } "bash ${command} 2>&1 | tee $out";
in
{
  # Both examples, as the guide has them, against what the guide says they print.
  guide-examples = check "standalone-guide-examples" { inherit packages tools bridges; } [ pkgs.diffutils lcnAppConfig tools ] (
    lib.concatStringsSep " " (
      [
        ./run.sh
        packages.default
        bridges
      ]
      ++ lib.imap0 (i: pkgs.writeText "expected-${toString i}") guide.outputs
    )
  );

  # A generated bridge against the real Runtime: what the C++ SDK's own tests can only ask of a stand-in.
  guide-rows = check "standalone-guide-rows" { inherit (rows) bundle; } [ tools ] "${./rows/run.sh} ${rows.bundle}";
}
