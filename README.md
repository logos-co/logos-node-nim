# `lcn-node` (`logos-co/logos-node-nim`)

One-command 7-module Logos Core Testnet v0.4 / devnet node launcher, package producer (`pack-all`), and packaged-node verification suite built reproducibly with Nix by the **Logos Core Team**.

`lcn-node` runs all seven Testnet v0.4 Logos Core modules side by side under a single `logosd` Runtime—each isolated in its own `logos-module-host` process (`hosted_dynamic`, `placement: "process"`):

| Instance | Module | Role |
|---|---|---|
| `storage` | `storage_module` | Logos Storage node (implements `lcn.storage_fetch` & `lcn.metrics_source`, SNS) |
| `lez_rln` | `lez_rln_module` | LEZ RLN registry & payer wallet (offline devnet or LEZ testnet sequencer) |
| `rln` | `rln_module` | RLN membership & prover/verifier (`rln` -> `lez_rln` route) |
| `membership_alloc` | `membership_allocation_client_module` | Sponsored RLN membership allocation client over libp2p |
| `delivery` | `delivery_module` | Logos Delivery / Waku messaging & kernel relay (`delivery` -> `rln`, implements `lcn.metrics_source`) |
| `blockchain` | `blockchain_module` | Logos Blockchain node (v4 + extends v3, v2 and v1 + implements `lcn.metrics_source`, `blockchain_public_read` and `blockchain_public_send`) |
| `openmetrics` | `openmetrics_module` | Loopback-only (`127.0.0.1`) OpenMetrics `/health` & `/metrics` exporter (least-privilege `lcn.metrics_source` -> `{blockchain, storage, delivery}`) |

## Quick Start

```bash
# Run a local 7-module offline devnet directly from GitHub
nix run github:logos-co/logos-node-nim

# Run with the Testnet v0.4 network profile (persistent data dir ~/.local/share/lcn-node-testnet-0.4)
nix run github:logos-co/logos-node-nim -- --network testnet-0.4

# Or from a local checkout
nix run .
```

On the first run in a fresh data directory (`~/.local/share/lcn-node` for `devnet`, `~/.local/share/lcn-node-testnet-0.4` for `testnet-0.4`; override with `--data-dir`, `LCN_NODE_DATA_DIR`, or `$XDG_DATA_HOME`), `lcn-node`:
1. Generates the standalone devnet blockchain keystore via `lcn-keygen` (mode `0600`) in `devnet` mode (in `testnet-0.4` mode, `blockchain_module` generates a fresh node keystore on first start).
2. Computes every library BLAKE3-256 hash, contract schema root (`lcn.storage_fetch`, `lcn.metrics_source`, and all 7 module contracts), configuration declaration, ordering constraint, W3-S preparation, and Capability Authority policy rule from the pinned Nix packages.
3. Initializes the `logosd` session and writes `lcn-node.json`.
4. Starts `logosd`, waits for all 7 instances to reach `ready` and `delivery_module` to reach `node_state: "running"`, prints `module ls`, and stays in the foreground.

### Network Profiles (`--network`)

- **`devnet` (default):** Loopback-only (`127.0.0.1`) offline standalone node with ephemeral free ports for Blockchain swarm/blend, Delivery, Storage, and OpenMetrics (`http://127.0.0.1:<port>/{health,metrics}`).
- **`testnet-0.4`:** Testnet v0.4 default protocol ports (`blockchain` `3000/udp`, `blend` `3400/udp`, `delivery` `9000/udp` + `30303/tcp+udp`, `storage` `8070`, `openmetrics` `127.0.0.1:9464`), optional `--genesis FILE` and `--metrics-port PORT`, persistent data directory `~/.local/share/lcn-node-testnet-0.4`.

  It listens on every interface (`0.0.0.0`), OpenMetrics excepted. The blockchain node is configured with `nat: "traversal"`: it may ask your router to open its port (PCP, NAT-PMP or UPnP). Delivery and Storage never ask for a port mapping; behind a NAT, forward their ports yourself if other nodes should reach them.

### Auth providers for `membership_alloc`

The launcher's policy has no rule for an auth provider, so `membership_allocation_client_module`'s `request` refuses `auth_provider` with `auth_failed` under `lcn-node`. Give the payload with `auth_payload`, or use an auth type that needs none.

### Who may call `blockchain` and `storage`

Only the operator's local CLI instance, `lcn_call` (`lcn-node ctl call`), reaches the two modules' own contracts. `openmetrics` reads both through `lcn.metrics_source`, and no rule names a consumer of another Runtime.

A rule covers one contract, so an interface that a module implements has rules of its own. The CLI has them for `lcn.storage_fetch` on `storage` and for `lcn.metrics_source` on `storage` and `delivery` (`lcn-node ctl call storage_module collect_metrics`), and `storage` may publish the event of `lcn.storage_fetch`.

On `blockchain` the CLI holds these policy classes of the `policy-classes.json` in the module's package, under contracts v3, v2 and v1: `chain-read`, `node-status`, `wallet-read`, `spend`, `keys` and `pow-mining` (`pow_start_mining`, `pow_stop_mining`; v3 only). `spend`, `keys` and `pow-mining` are for local subjects only (`"remote": "never"`). On `storage` it holds the whole contract, the administrative `name_publish` and `name_stop_publishing` among it. The flake check `policy` evaluates the launcher's rules for each of them.

The module's main contract is v4, which adds two interfaces for callers whom the operator does not know, `blockchain_public_read` and `blockchain_public_send`. **`lcn-node` serves no such caller:** nobody holds the classes `public-read` and `public-send`, and the module takes no stranger's transaction without `public_send` in its configuration. On v4 itself and on the two interfaces the CLI may only see that they are there (`discover`).

So a call on `blockchain_module` has to name v3, v2 or v1. `lcn-node ctl call` and `lcn-node ctl subscribe` ask for v3 where you give no `--contract`, and say so on stderr. `logosctl` itself, without `lcn-node ctl`, needs `--contract` with the root (`blockchain_v3_root` in `<data-dir>/lcn-node.json`), and answers `NOT_AUTHORISED` without it.

**Subscribe on v3.** `blockchain` publishes its events on v4 and v3 alone, so a subscription with the root of v2 or v1 opens and stays silent. So does one on `blockchain_public_read`, if a rule of yours allows it.

### Your own changes to the configuration

**Write your own rules and settings into `<data-dir>/config/own-changes`.** The configuration is `lcn-node`'s: every start and every `lcn-node upgrade` sets its own again, and then runs the lines of that file on it. The first start makes the file, with the format in its comments. It takes two commands of `logosctl`, one for each line:

```text
# the CLI may not call upload_file
policy add-rule --kind deny --subject-instance lcn_call --action call --contract storage_module --method upload_file --provider storage
# less in the log
daemon config module-config blockchain --set log.level=warn
```

- **Names are the ones you see.** `storage` means the present instance, also when an upgrade has made it `storage_g2`; so does every name that it had. `--contract storage_module` is the contract of this build. Leave out the contract's files, `--file` and hex roots.
- **A deny rule on `blockchain_module` holds for every version of its contract** (v4, v3, v2, v1). `--contract blockchain_module:v2` is that one alone. An allow rule is for the current version. When an upgrade brings another current version, `upgrade` names the allow rules that move to it, and beside each the deny rules for the version before alone, which might no longer limit it. **The current version is v4 now, and it was v3:** an allow rule with `--contract blockchain_module` is for v4 alone from this build on, and a module that asks for v3 is refused. Write `--contract blockchain_module:v3` to keep it.
- **An interface needs a rule of its own**, as above. A deny rule on `blockchain_module` leaves `lcn.metrics_source` open, and the start says so. It leaves `blockchain_public_read` and `blockchain_public_send` open too, where nobody has a right as long as no rule of yours gives one.
- **A line that names what this build does not have stops the start** before anything is set, and so does a value that the module's schema refuses. All such lines are named at once. Put `#` before a line to start without it. `upgrade` checks the file before it stops the node.
- **`lcn-node changes` checks the file without a start,** also while the node runs, and says what each line gives. Its exit status is 1 when a line is at fault. While the node starts or stops it refuses: run it again then.
- **Try a line on the running node first:** `lcn-node ctl policy add-rule …` reads the names in the same way.
- **A setting's value can be secret.** `lcn-node` shows keys only, also for a line that is at fault, and gives the value to no other program as an argument. What you type after `lcn-node ctl` is an argument: while the command runs another user of the machine can read it, and it is in your shell's history.
- **A setting is `--set KEY=VALUE`, `--unset KEY` or `--patch-json JSON`.** `--unset` removes an optional key.
- **The file has to be yours alone** (mode 0600): whoever can write it decides who may do what on the node. A line can also give what no command gives a running node, such as control for `logosctl`. Each start names the lines that do.

What you change in another way:

| | At the next start or upgrade |
|---|---|
| a deny rule that you added to the node with `logosctl` | written into the file under `# taken over by lcn-node`, and stays. If no line can say it, the start stops and shows it |
| another rule of your own | goes. `lcn-node` prints its line, for the file |
| a rule of `lcn-node`'s that you removed | comes back. To keep away what it allows, write a deny rule |
| anything set with `daemon config set` | goes |
| a module's value set with `config stage` | stays. It stays with the instance as long as the build and your lines give the module the same value as before. Where they give another one, or an upgrade gives the module a new name, `lcn-node` first writes the keys that you changed into the file, as a line under `# taken over by lcn-node`. The start names the keys. If no line can say a value, or this build has no such key, nothing is set and the start stops |
| the same key, on the node and in the file | the later one holds: your line, when you wrote it or changed it after the node got its configuration, and else the change on the node. The start says which keys of the node a line of the file replaces. But a new line that gives the module the value that the configuration gave before has no effect: the change on the node stays in force. The start and `lcn-node changes` then name the key and the command that takes the change on the node back |
| a module's permissions set with `permissions set` | stay with the instance. A module without `host-ambient` cannot start, so a start names it, and `upgrade` stops before it moves anything. Both name the command that gives it back, and the rule that `permissions set` needs. At a start the module then has to be started too, before `lcn-node` stops waiting (`--startup-timeout`); the start names that command as well |
| a grant issued by hand to a module that gets a new name | not carried over. `upgrade` lists them, where a rule lets the CLI read grants |

`lcn-node` keeps the configuration that it replaces, readable for you alone: `config/replaced/replaced-configuration-<time>.cbor` at a start, `config/replaced/pre-upgrade-configuration-<time>.cbor` at an upgrade. Beside each lie the lines of `own-changes` that it had (`.own-changes`). `lcn-node` reads them to tell what you changed on the running node, so leave the newest ones there. What you change while `logosd` runs for an upgrade is kept too, under the first name. `lcn-node ctl policy show --file FILE` prints the rules in one.

### Commands

- `lcn-node [run]` — Configure if new, start all 7 modules, stay in the foreground (`--data-dir DIR`, `--network devnet|testnet-0.4`, `--startup-timeout SEC`, `--blockchain-port PORT`, `--blend-port PORT`, `--metrics-port PORT`, `--genesis FILE`).
- `lcn-node upgrade` — State-preserving upgrade (L3): cleanly stops `logosd` (`logosctl daemon stop --wait`), compares the existing session's `daemon-config.cbor` against the current Nix build, mints a new generation instance name (e.g. `storage` -> `storage_g2`) for each module whose pinned artifact/contract facts changed, emits `state_transfers` (`mode: "move"`), applies via `logosctl daemon config set`, restarts `logosd` to execute the atomic move and verify all 7 instances reach `ready`, and updates `lcn-node.json` without losing keys or state.
- `lcn-node ctl ARGS...` — Run `logosctl --session-dir <data>/session ARGS...` against the node:
  ```bash
  nix run github:logos-co/logos-node-nim -- ctl module ls
  nix run github:logos-co/logos-node-nim -- ctl route ls
  nix run github:logos-co/logos-node-nim -- ctl call blockchain_module cryptarchia_info
  nix run github:logos-co/logos-node-nim -- ctl call delivery_module node_state
  nix run github:logos-co/logos-node-nim -- ctl call lez_rln_module wallet_status
  nix run github:logos-co/logos-node-nim -- ctl call membership_allocation_client_module peer_id
  nix run github:logos-co/logos-node-nim -- ctl call storage_module storage.status
  nix run github:logos-co/logos-node-nim -- ctl call openmetrics_module get_info
  ```
- `lcn-node changes` — Check `config/own-changes` and say what each line gives (see "Your own changes to the configuration").
- `lcn-node stop` — Gracefully stop a node whose launcher is gone.
- `lcn-node reset [--yes]` — Remove `lcn-node`'s entries from the data directory after confirmation, `config/own-changes` with them.

### Clean Shutdown (W3-S Preparations)

Pressing **Ctrl+C** (or sending `SIGTERM` / `SIGHUP`) runs `logosctl daemon stop --wait`. Because `daemon-config.cbor` configures W3-S `orchestration.preparations` for `storage` (`stop` / undo `start`), `delivery` (`stop` / undo `start`), and `openmetrics` (`stop` / undo `start`) with `prepare_grace_ms: 20000`, `logosd`'s orchestrator cleanly prepares all three modules before shutdown without any manual CLI stop step. All seven instance intents remain `requested`, so the next start automatically resumes them with their persisted state.

A second `SIGINT`/`SIGTERM` sends `SIGTERM` directly to `logosd`; a third sends `SIGKILL`. `SIGHUP` starts the clean stop and never escalates. If a `SIGHUP` ends `daemon stop` itself, the launcher runs it once more.

### Upgrading Without Reset (`lcn-node upgrade`)

`logosd` retains each instance's library digest, contract roots, and configuration declaration (`G160`). `lcn-node` records this build's fingerprint in `lcn-node.json` and refuses a mismatched build on `run` before writing anything. To migrate persistent state (keys, chain DB, block store, RLN keystore) to a newer build in place without `reset`, run:

```bash
nix run github:logos-co/logos-node-nim -- upgrade
```

The state is **moved, not copied**: the old instances are retired, and an older build cannot run the directory afterwards. Nothing takes a snapshot. The only way back is a copy of `<data-dir>/session/state` made while the node was stopped, so make one first if the directory holds keys you need.

A module whose configuration schema changed gets a new instance too, since an instance keeps its configuration binding (CONFIGURATION l.145, l.255). Its new configuration is this build's, complete, with the lines of `config/own-changes` and with what you set on the running node. Where the schema changed, `upgrade` names the keys that are yours: that a value still fits does not say that it means the same. Its whole state directory moves with it: for `blockchain` that is the chain, the keystore and the spend records (`spends.cbor`), so `spend_status` still answers for a request made before the upgrade.

An upgrade that fails (a module that does not start, an interrupted launcher) can be run again with the same or a newer build: it continues the moves that did not finish. The configuration it replaced is kept in `config/replaced/pre-upgrade-configuration-<time>.cbor`, also when no module had to move. A taken port stops the upgrade before it writes anything.

Path-only changes under equal bytes are re-applied cleanly offline with `daemon config set`.

## One-Command Logos Core Package Producer (`#pack-all`)

Produce signed `.lgx` bundles for all 10 non-Storage Logos Core modules (`logos.lez_rln`, `logos.rln`, `logos.membership_alloc`, `logos.delivery`, `logos.blockchain`, `logos.openmetrics`, `logos.chat`, `logos.membership_allocation`, `logos.lez_core`, `logos.lez_indexer`) in a single command backed by `lcn-pkg pack` from `logos-core-nim`:

```bash
# 1. Generate a signing key
nix run github:logos-co/logos-node-nim#lcn-pkg -- keygen --out:./dev.key

# 2. Pack and sign all 10 non-Storage Logos Core modules
nix run github:logos-co/logos-node-nim#pack-all -- \
  --key ./dev.key \
  --kid dev \
  --out ./pkgs \
  --version 0.5.0

# Or stage unsigned multi-platform trees (for merge-stages / external signing)
nix run github:logos-co/logos-node-nim#pack-all -- \
  --stage-only ./staged \
  --version 0.5.0

# Or select a subset of modules
nix run github:logos-co/logos-node-nim#pack-all -- \
  --key ./dev.key --kid dev --out ./pkgs --modules delivery,blockchain,openmetrics,chat,lez_core
```

## Packaged Node Flow (`N-6b`: `pack-all` + `lcn-pkg catalog-from` + Loopback Storage + `logos_package_manager`)

`lcn-node` exports the packaging tools (`pack-all`, `lcn-pkg`, `lcn-pack`, and `logosd` with its bundled companion `liblogos_package_manager` library) and a reproducible end-to-end packaged-node check (`checks.<system>.e2e-packaged`):

1. **One-command `.lgx` producer (`pack-all` + `lcn-pkg`):** Generates a fresh SLH-DSA-SHA2-192s signing key (`lcn-pkg keygen`), packs all 10 non-Storage Logos Core modules with `pack-all` (backed by `lcn-pkg pack`), verifies `--stage-only` (configured `openmetrics` and zero-config `lez_core`), and runs `lcn-pkg verify` on every produced `.lgx` archive.
2. **2-node loopback Storage seeder + `lcn-pkg catalog-from`:** Runs a loopback `storage_module` seeder instance, uploads the signed `.lgx` archives, builds canonical catalogs directly from the `.lgx` archives and Storage locators via `lcn-pkg catalog-from`, and bootstraps the node's static `storage` instance to the seeder's SPR over real libp2p loopback `lcn.storage_fetch`.
3. **Cold start & `D7` auto-recovery:** Initializes the node with `--development` and a development trust anchor (`logosctl trust anchor add --development`), verifies `package_manager` starts without blocking on `storage`, confirms configured package-backed `lez_rln` starts in `unloaded` / `requested` / `prerequisite-unavailable` before install, and verifies automatic recovery to `ready` once installed.
4. **Runtime `module create --package` (`D1` form `(b)` + Option 2 auto-grants):** Dynamically creates, starts, and calls `rln_module`, `membership_allocation_client_module`, `delivery_module`, and zero-config `lez_core` with zero operator policy rules and no daemon restart.
5. **Restart persistence (`TF-44`):** Clean W3-S `daemon stop --wait`, restart, PM kept catalog, fresh handoffs, preserved module state, and pin-store replay (`module create rln_module` without `--package`).
6. **Live update, `RUN-0997`, removal & `state_transfers`:** Publishes catalog sequence 2 via `lcn-pkg catalog-from` with `logos.lez_rln@0.5.1`, runs `logosctl package update --to 0.5.1`, confirms the running `0.5.0` instance stays untouched (`RUN-0997`), retires dynamic instances (no revocation on retirement: their Option 2 auto-grants stay, G728) and removes their packages, and upgrades via replacement instance `lez_rln_v2` (`0.5.1`) with `state_transfers`.
7. **Release-flavour check:** Initializes a second production session (`development: false`) with the same `--development` anchor and confirms `logosctl package install` cleanly refuses the dev-signed package (`signature-verification-failed`).

## Flake Packages & Apps

- `packages.<system>.default` / `lcn-node` — 7-module devnet & Testnet v0.4 launcher (`apps.<system>.default`)
- `packages.<system>.pack-all` — one-command `.lgx` package producer for all 10 non-Storage Logos Core modules (`apps.<system>.pack-all`)
- `packages.<system>.lcn-keygen` — devnet blockchain keystore generator
- `packages.<system>.lcn-pack` — `.lgx` staging & packaged-node daemon-config helper (`apps.<system>.lcn-pack`)
- `packages.<system>.lcn-pkg` — `lcn-pkg` LGX package producer & verification CLI (`apps.<system>.lcn-pkg`)
- `packages.<system>.logosd` — `logosd` daemon (includes companion `liblcn_call` and `liblogos_package_manager`)
- `packages.<system>.logosctl` — `logosctl` daemon CLI (`apps.<system>.logosctl`)
- `packages.<system>.logos-module-host`, `logos-remote`, and all 11 module packages (`storage-module`, `lez-rln-module`, `rln-module`, `membership-allocation-client-module`, `delivery-module`, `blockchain-module`, `openmetrics-module`, `chat-module`, `membership-allocation-module`, `lez-core-module`, `lez-indexer-module`)

## Checks

```bash
# Evaluate flake metadata & outputs
nix flake metadata --no-update-lock-file
nix flake check --no-build --no-update-lock-file

# Build the launcher and packaging tools
nix build .#lcn-node .#pack-all .#lcn-pkg .#lcn-pack

# Full 7-module E2E check (all 7 modules, OpenMetrics /health & /metrics, routes, loopback, restart, lcn-node upgrade)
nix build .#checks.x86_64-linux.e2e --no-update-lock-file

# Packaged node E2E check (pack-all, lcn-pkg catalog-from, loopback Storage seeder, PM, live update, release check)
nix build .#checks.x86_64-linux.e2e-packaged --no-update-lock-file

# The launcher's policy: who may call the operator-only methods of blockchain and storage
nix build .#checks.x86_64-linux.policy --no-update-lock-file

# config/own-changes without a node: names, versions, faulty lines, the way from a rule to a line, the file's rights
nix build .#checks.x86_64-linux.own-changes --no-update-lock-file

# The same reader as a program for other launchers (docs/OWN-RULES-READER.md)
nix build .#checks.x86_64-linux.own-rules-reader --no-update-lock-file

# 29-case launcher lifecycle check suite (7 modules + W3-S stop + lcn-node upgrade)
nix build .#checks.x86_64-linux.launcher --no-update-lock-file

# Static linking (mobile plan M2.1): the Rust SDK's meter_module and the C++ SDK's template
# greeter_module, linked into one host and realized direct_static through the tables
# `lcn-common static-table` writes from their linker lists (no dlopen, no dlsym)
nix build .#checks.x86_64-linux.static-table --no-update-lock-file
```

> **Hardware note:** On `x86_64-linux`, `blockchain_module` requires a CPU with the `adx` instruction set (`G116`).

> **Mobile demo apps:** The Android APK, iOS Swift app, and desktop remote-node companions have moved to [`logos-co/logos-core-mobile-demo`](https://github.com/logos-co/logos-core-mobile-demo).

### The guide for a standalone app

Two checks build a project out of the code blocks of
[`docs/STANDALONE-APP.md`](https://github.com/logos-co/logos-core-nim/blob/master/docs/STANDALONE-APP.md) at the revision
of the input `logos-core-guide`, so nobody keeps a copy of it. The guide's own `flake.nix` is evaluated for them too, with this
flake's inputs in place of the default branches that it names. They need none of the node's modules.

```bash
# Both examples as the guide has them, against what it says they print, and the rules that the guide writes by hand against
# those that `lcn-app-config` writes
nix build .#checks.x86_64-linux.guide-examples --no-update-lock-file

# The class that the C++ SDK generates for an app (its host bridge), against the real Runtime and Capability Authority:
# permissions, a provider that comes late, stands still, dies or is in another Runtime, a call that the app gives up, and
# the app's end during a call
nix build .#checks.x86_64-linux.guide-rows --no-update-lock-file
```
