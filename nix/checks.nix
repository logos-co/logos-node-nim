{
  pkgs,
  packages,
}:
let
  lib = pkgs.lib;
  isLinux = pkgs.stdenv.hostPlatform.isLinux;
  inherit (packages)
    lcn-node
    lcn-pack
    pack-all
    lcn-pkg
    logosd
    logosctl
    ;

  # [G272] In the Nix Linux build sandbox, store paths are owned by `nobody` (65534),
  # which logosd refuses for `module_host`. Copy logos-module-host to a builder-owned
  # directory so the sandbox check runs identically to a real deployment.
  sandboxHostSetup = ''
    mkdir -p "$TMPDIR/host"
    cp "${logosd}/libexec/logos-core/logos-module-host" "$TMPDIR/host/logos-module-host"
    chmod 0755 "$TMPDIR/host/logos-module-host"
    export LCN_NODE_MODULE_HOST="$TMPDIR/host/logos-module-host"
  ''
  + lib.optionalString (!isLinux) ''
    # On macOS, nixpkgs' pkgs.procps ships only `watch`; append /usr/bin for `pgrep`.
    export PATH="$PATH:/usr/bin"
  '';
in
{
  e2e =
    pkgs.runCommand "lcn-node-e2e"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.curl
          pkgs.jq
          pkgs.gnugrep
          pkgs.gnused
          pkgs.gawk
          pkgs.diffutils
          pkgs.procps
        ]
        ++ lib.optionals isLinux [ pkgs.iproute2 ];
      }
      ''
        set -euo pipefail
        ${sandboxHostSetup}
        # [G58] Unique short path under /tmp so unix socket sun_path stays well under 79 bytes
        # and concurrent/multi-user macOS Nix builders (_nixbld*) never collide on /tmp/lcn.
        LCN_E2E_DIR=$(mktemp -d /tmp/lcn-e2e-XXXXXX)
        trap 'rm -rf "$LCN_E2E_DIR"' EXIT
        export LCN_NODE_PKG="${lcn-node}"
        export LCN_NODE_BIN="${lcn-node}/bin/lcn-node"
        export LCN_E2E_DIR
        bash "${../tests/e2e_full_node.sh}" 2>&1 | tee "$out"
      '';

  launcher =
    pkgs.runCommand "lcn-node-launcher"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.curl
          pkgs.jq
          pkgs.gnugrep
          pkgs.gnused
          pkgs.gawk
          pkgs.diffutils
          pkgs.findutils
          pkgs.procps
          pkgs.perl
          pkgs.python3
        ];
      }
      ''
        set -euo pipefail
        ${sandboxHostSetup}
        # [G58] Unique short path under /tmp so $LCN_CHECK_DIR/dN/session stays well under 79 bytes
        # and concurrent/multi-user macOS Nix builders (_nixbld*) never collide on /tmp/lcn.
        # launcher_check.sh requires $LCN_CHECK_DIR not to exist beforehand.
        LCN_CHECK_BASE=$(mktemp -d /tmp/lcn-lc-XXXXXX)
        trap 'rm -rf "$LCN_CHECK_BASE"' EXIT
        export LCN_NODE_PKG="${lcn-node}"
        export LCN_CHECK_DIR="$LCN_CHECK_BASE/lc"
        bash "${../tests/launcher_check.sh}" 2>&1 | tee "$out"
      '';

  # The launcher's policy, built with the wrapper's own environment.
  policy =
    pkgs.runCommand "lcn-node-policy"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
        ];
      }
      ''
        set -euo pipefail
        eval "$(grep '^export LCN_NODE_' "${lcn-node}/bin/lcn-node")"
        "${lcn-node.policy-check}/bin/policy-check" 2>&1 | tee "$out"
        # A policy-classes.json of another format is refused, not read as if it were this one.
        cp -r "$LCN_NODE_BLOCKCHAIN_MODULE" "$TMPDIR/other" && chmod -R u+w "$TMPDIR/other"
        classes="$TMPDIR/other/share/logos-blockchain-module/policy-classes.json"
        refused() { # WHAT MESSAGE
          if LCN_NODE_BLOCKCHAIN_MODULE="$TMPDIR/other" "${lcn-node.policy-check}/bin/policy-check" >"$TMPDIR/other.log" 2>&1 ||
            ! grep -qF "$2" "$TMPDIR/other.log"; then
            cat "$TMPDIR/other.log"
            echo "a policy-classes.json with $1 is not refused"
            exit 1
          fi
        }
        for format in v1 v3; do
          sed -i "s/policy-classes\.v[0-9]*/policy-classes.$format/" "$classes"
          refused "format $format" "the format is not logos-core-nim.policy-classes.v2"
        done
        # Nor is one that gives the operator's CLI something on the main contract.
        sed -i 's/policy-classes\.v[0-9]*/policy-classes.v2/; s/"contract": "v3"/"contract": "v4"/' "$classes"
        refused "a class on v4" "the class chain-read stands on v4, the main contract, which has none"
        echo "ok: policy-classes.json of another format, or with a class on v4, is refused" | tee -a "$out"
      '';

  # config/own-changes without a node, on macOS too: its rights are the system's.
  own-changes =
    pkgs.runCommand "lcn-node-own-changes"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
        ];
      }
      ''
        set -euo pipefail
        eval "$(grep '^export LCN_NODE_' "${lcn-node}/bin/lcn-node")"
        "${lcn-node.own-changes-check}/bin/own-changes-check" 2>&1 | tee "$out"
      '';

  # The same reader as a program (docs/OWN-RULES-READER.md), with no package of this repository.
  own-rules-reader = packages.own-rules-reader.check;

  e2e-packaged =
    pkgs.runCommand "lcn-node-e2e-packaged"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.jq
          pkgs.gnugrep
          pkgs.gnused
          pkgs.gawk
          pkgs.procps
        ];
      }
      ''
        set -euo pipefail
        ${sandboxHostSetup}
        # [G58] Unique short path under /tmp so unix socket sun_path stays well under 79 bytes
        # and concurrent/multi-user macOS Nix builders (_nixbld*) never collide on /tmp/lcn.
        LCN_PKG_E2E_DIR=$(mktemp -d /tmp/lcn-pkg-XXXXXX)
        trap 'rm -rf "$LCN_PKG_E2E_DIR"' EXIT
        export LCN_LOGOSD_BIN="${logosd}/bin/logosd"
        export LCN_LOGOSCTL_BIN="${logosctl}/bin/logosctl"
        export LCN_PKG_BIN="${lcn-pkg}/bin/lcn-pkg"
        export LCN_PACK_BIN="${lcn-pack}/bin/lcn-pack"
        export LCN_PACK_ALL_BIN="${pack-all}/bin/pack-all"
        export LCN_PKG_E2E_DIR
        bash "${../tests/e2e_packaged_node.sh}" 2>&1 | tee "$out"
      '';
}
