# `lcn-node` (`logos-co/logos-node-nim`)

One-command local 5-module Logos Core devnet node and packaged-node verification suite built reproducibly with Nix by the **Logos Core Team**.

`lcn-node` runs all five Logos Core modules side by side under a single `logosd` Runtime—each isolated in its own `logos-module-host` process (`hosted_dynamic`, `placement: "process"`)—on loopback with zero external network access:

| Instance | Module | Role |
|---|---|---|
| `storage` | `storage_module` | Logos Storage node (also implements `lcn.storage_fetch`) |
| `lez_rln` | `lez_rln_module` | LEZ RLN registry & payer wallet (offline operator binding) |
| `rln` | `rln_module` | RLN membership & prover/verifier (`rln` -> `lez_rln` route) |
| `delivery` | `delivery_module` | Logos Delivery / Waku messaging (`delivery` -> `rln` route) |
| `blockchain` | `blockchain_module` | Logos Blockchain single-node standalone devnet (v2 + extends v1) |

## Quick Start

```bash
# Run directly from GitHub
nix run github:logos-co/logos-node-nim

# Or from a local checkout
nix run .
```

On the first run in a fresh data directory (`~/.local/share/lcn-node`; override with `--data-dir`, `LCN_NODE_DATA_DIR`, or `$XDG_DATA_HOME`), `lcn-node`:
1. Generates the devnet blockchain keystore via `lcn-keygen` (mode `0600`).
2. Computes every library BLAKE3-256 hash, contract schema root, configuration declaration, ordering constraint, W3-S preparation, and Capability Authority policy rule from the pinned Nix packages.
3. Initializes the `logosd` session, installs the keystore, and writes `lcn-node.json`.
4. Starts `logosd`, waits for all 5 instances to reach `ready` and `delivery_module` to reach `node_state: "running"`, prints `module ls`, and stays in the foreground.

### Commands

- `lcn-node [run]` — Configure if new, start all 5 modules, stay in the foreground (`--data-dir DIR`, `--startup-timeout SEC`, `--blockchain-port PORT`, `--blend-port PORT`).
- `lcn-node ctl ARGS...` — Run `logosctl --session-dir <data>/session ARGS...` against the node:
  ```bash
  nix run github:logos-co/logos-node-nim -- ctl module ls
  nix run github:logos-co/logos-node-nim -- ctl route ls
  nix run github:logos-co/logos-node-nim -- ctl call blockchain_module cryptarchia_info
  nix run github:logos-co/logos-node-nim -- ctl call delivery_module node_state
  nix run github:logos-co/logos-node-nim -- ctl call lez_rln_module wallet_status
  nix run github:logos-co/logos-node-nim -- ctl call storage_module storage.status
  ```
- `lcn-node stop` — Gracefully stop a node whose launcher is gone.
- `lcn-node reset [--yes]` — Remove `lcn-node`'s entries from the data directory after confirmation.

### Clean Shutdown (W3-S Preparations)

Pressing **Ctrl+C** (or sending `SIGTERM` / `SIGHUP`) runs `logosctl daemon stop --wait`. Because `daemon-config.cbor` configures W3-S `orchestration.preparations` for `storage` (`stop` / undo `start`) and `delivery` (`stop` / undo `start`) with `prepare_grace_ms: 20000`, `logosd`'s orchestrator cleanly prepares both modules before shutdown without any manual CLI stop step (with `logosd` natively emitting `implements`/`extends` discover grants in `preparationGrants`). All five instance intents remain `requested`, so the next start automatically resumes them with their persisted state.

A second `SIGINT`/`SIGTERM` sends `SIGTERM` directly to `logosd`; a third sends `SIGKILL`. `SIGHUP` starts the clean stop and never escalates.

### One Data Directory, One Build

`logosd` retains each instance's library digest, contract roots, and configuration declaration (`G160`). `lcn-node` records this build's fingerprint in `lcn-node.json` and refuses a mismatched build before writing anything. Path-only changes under equal bytes are re-applied cleanly offline with `daemon config set`.

## Packaged Node Flow (`N-6b`: `.lgx` + Loopback Storage + `logos_package_manager` + Step `5-8`)

In addition to the direct 5-module devnet launcher (`N-6a`), `lcn-node` exports the packaging tools (`lcn-pkg`, `lcn-pack`, and `logosd` with its bundled companion `liblogos_package_manager` library) and a reproducible end-to-end packaged-node check (`checks.<system>.e2e-packaged`):

1. **Dev-signed `.lgx` producer (`lcn-pkg` + `lcn-pack`):** Generates a fresh SLH-DSA-SHA2-192s signing key (`lcn-pkg keygen`), builds canonical manifests with embedded module binaries and configuration schema/default artifacts, signs (`lcn-pkg sign`), packs (`lcn-pkg lgx pack`), and verifies (`lcn-pkg verify`) `.lgx` archives for real node modules (`logos.lez_rln@1.0.0`, `logos.lez_rln@1.0.1`, `logos.rln@1.0.0`, `logos.delivery@1.0.0`).
2. **2-node loopback Storage seeder:** Runs a loopback `storage_module` seeder instance, uploads the signed `.lgx` archives and canonical catalog (`lcn-pkg catalog`) via `storage.upload_file`, and bootstraps the node's base (non-packaged) `storage` instance to the seeder's SPR so `logos_package_manager` fetches everything over real libp2p loopback `lcn.storage_fetch`.
3. **Cold start & `D7` auto-recovery:** Initializes the node with `--development` and a development trust anchor (`logosctl trust anchor add --development`), verifies `package_manager` starts without blocking on `storage`, confirms configured package-backed `lez_rln` (`form (a)`) starts in `unloaded` / `requested` / `prerequisite-unavailable` before install, and verifies automatic recovery to `ready` with verified package & signer in `module summary` once installed.
4. **Runtime `module create --package` (`D1` form `(b)` + Option 2 auto-grants):** Dynamically creates, starts, and calls `rln_module` (`logos.rln@1.0.0`) and `delivery_module` (`logos.delivery@1.0.0`) with zero operator policy rules and no daemon restart.
5. **Restart persistence (`TF-44`):** Clean W3-S `daemon stop --wait`, restart, PM kept catalog, fresh handoffs, preserved module state, and pin-store replay (`module create rln_module` without `--package`).
6. **Live update, `RUN-0997`, removal & `state_transfers`:** Publishes catalog sequence 2 with `logos.lez_rln@1.0.1`, runs `logosctl package update --to 1.0.1`, confirms the running `1.0.0` instance stays untouched (`RUN-0997`), retires dynamic instances (verifying Option 2 auto-grant revocation) and removes their packages, and upgrades via replacement instance `lez_rln_v2` (`1.0.1`) with `state_transfers`.
7. **Release-flavour check:** Initializes a second production session (`development: false`) with the same `--development` anchor and confirms `logosctl package install` cleanly refuses the dev-signed package (`signature-verification-failed`).

## Flake Packages & Apps

- `packages.<system>.default` / `lcn-node` — 5-module devnet launcher
- `packages.<system>.lcn-keygen` — devnet blockchain keystore generator
- `packages.<system>.lcn-pack` — `.lgx` staging & packaged-node daemon-config helper
- `packages.<system>.lcn-pkg` — `lcn-pkg` LGX package producer & verification CLI (from `logos-core-nim`)
- `packages.<system>.logosd` — `logosd` daemon (includes companion `liblcn_call` and `liblogos_package_manager`)
- `packages.<system>.logosctl` — `logosctl` daemon CLI
- `packages.<system>.logos-module-host`, `logos-remote`, and all 5 module packages (`storage-module`, `lez-rln-module`, `rln-module`, `delivery-module`, `blockchain-module`)

## Checks

```bash
# Evaluate flake metadata & outputs
nix flake metadata --no-update-lock-file
nix flake check --no-build --no-update-lock-file

# Build the launcher and packaging tools
nix build .#lcn-node
nix build .#lcn-pkg .#lcn-pack

# Full 5-module E2E check (N-6a: all 5 modules, routes, events, loopback sockets, restart persistence)
nix build .#checks.x86_64-linux.e2e --no-update-lock-file

# Packaged node E2E check (N-6b: lcn-pkg, loopback Storage seeder, PM, Step 5-8, live update, release check)
nix build .#checks.x86_64-linux.e2e-packaged --no-update-lock-file

# 18-case launcher lifecycle check suite (5 modules + W3-S stop)
nix build .#checks.x86_64-linux.launcher --no-update-lock-file
```

> **Hardware note:** On `x86_64-linux`, `blockchain_module` requires a CPU with the `adx` instruction set (`G116`).
