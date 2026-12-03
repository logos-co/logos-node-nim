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
        # [G58] Short path under /tmp/lcn so unix socket sun_path stays well under 79 bytes.
        rm -rf /tmp/lcn/e2e
        mkdir -p /tmp/lcn/e2e
        export LCN_NODE_PKG="${lcn-node}"
        export LCN_NODE_BIN="${lcn-node}/bin/lcn-node"
        export LCN_E2E_DIR="/tmp/lcn/e2e"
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
        # [G58] Short path under /tmp/lcn so /tmp/lcn/lc/dN/session stays well under 79 bytes.
        rm -rf /tmp/lcn/lc
        export LCN_NODE_PKG="${lcn-node}"
        export LCN_CHECK_DIR="/tmp/lcn/lc"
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
      '';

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
        # [G58] Short path under /tmp/lcn so unix socket sun_path stays well under 79 bytes.
        rm -rf /tmp/lcn/pkg
        mkdir -p /tmp/lcn/pkg
        export LCN_LOGOSD_BIN="${logosd}/bin/logosd"
        export LCN_LOGOSCTL_BIN="${logosctl}/bin/logosctl"
        export LCN_PKG_BIN="${lcn-pkg}/bin/lcn-pkg"
        export LCN_PACK_BIN="${lcn-pack}/bin/lcn-pack"
        export LCN_PACK_ALL_BIN="${pack-all}/bin/pack-all"
        export LCN_PKG_E2E_DIR="/tmp/lcn/pkg"
        bash "${../tests/e2e_packaged_node.sh}" 2>&1 | tee "$out"
      '';
}
