# `lcn-node`

One-command local 5-module Logos Core devnet node built reproducibly with Nix.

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
  nix run . -- ctl module ls
  nix run . -- ctl route ls
  nix run . -- ctl call blockchain_module cryptarchia_info
  nix run . -- ctl call delivery_module node_state
  nix run . -- ctl call lez_rln_module wallet_status
  nix run . -- ctl call storage_module storage.status
  ```
- `lcn-node stop` — Gracefully stop a node whose launcher is gone.
- `lcn-node reset [--yes]` — Remove `lcn-node`'s entries from the data directory after confirmation.

### Clean Shutdown (W3-S Preparations)

Pressing **Ctrl+C** (or sending `SIGTERM` / `SIGHUP`) runs `logosctl daemon stop --wait`. Because `daemon-config.cbor` configures W3-S `orchestration.preparations` for `storage` (`stop` / undo `start`) and `delivery` (`stop` / undo `start`) with `prepare_grace_ms: 20000`, `logosd`'s orchestrator cleanly prepares both modules before shutdown without any manual CLI stop step. All five instance intents remain `requested`, so the next start automatically resumes them with their persisted state.

A second `SIGINT`/`SIGTERM` sends `SIGTERM` directly to `logosd`; a third sends `SIGKILL`. `SIGHUP` starts the clean stop and never escalates.

### One Data Directory, One Build

`logosd` retains each instance's library digest, contract roots, and configuration declaration (`G160`). `lcn-node` records this build's fingerprint in `lcn-node.json` and refuses a mismatched build before writing anything. Path-only changes under equal bytes are re-applied cleanly offline with `daemon config set`.

## Checks

```bash
# Evaluate flake metadata & outputs
nix flake metadata --no-update-lock-file
nix flake check --no-build

# Build the launcher package
nix build .#lcn-node

# Full 5-module E2E check (all 5 modules, routes, events, loopback sockets, restart persistence)
nix build .#checks.x86_64-linux.e2e

# 18-case launcher lifecycle check suite (updated for 5 modules + W3-S stop)
nix build .#checks.x86_64-linux.launcher
```

> **Hardware note:** On `x86_64-linux`, `blockchain_module` requires a CPU with the `adx` instruction set (`G116`).
