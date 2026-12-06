# lcn-node/mobile

**A demo, not a supported product.** This directory runs Logos Core and some of its modules
inside one process, the way a phone app would (the mobile plan, M2). Nothing here is part of
lcn-node's packages, its default package, or its `nix flake check`. Nothing promises an API or
a release, and no fix in a module library is made for it.

It is a flake of its own. Its inputs are lcn-node and `logos-core-nim` (pinned to the C1
revision carrying `builtin_orchestrator`, G954-G956), by address. Every SDK, daemon and desktop
module package comes from lcn-node's lock, while the Runtime library and the config generators
all come from that single `logos-core-nim` revision, so the generator and the library never
disagree. A local branch is given only as `--override-input lcn-node git+file:///…?rev=…`, so
no local path enters `flake.lock`. The Android SDK and NDK come from logos-sdk-common's
`android` outputs alone (DECISIONS I46).

## M2.2, the early spike

The spike asks one question: can these libraries share one process? A module that cannot
is reported with the exact cause: the symbol, the library, the signal, the thread, or
whatever clashed.

### Desktop: `spike-desktop` (Linux, macOS)

One program links liblogos_runtime and four desktop module libraries as their packages build
them: storage, delivery, rln and openmetrics, at the tips lcn-node v0.5.0 locks. It also links
`spike_module` (`spike/spike_module.nim`). Each library is registered `direct_static`, through
the table `lcn-common static-table` writes from that library's own linker list. The program
loads and looks up nothing at run time: no `dlopen`, no `dlsym`.

The app-config sets `builtin_orchestrator: true` (G954) with `orch` (`lcn_orchestrator`) as the
orchestration instance and `"disabled"` restart overrides for `storage`, `delivery` and `rln`
(G956). `spike_module` is a plain lcn-gen kit module with no contract; it never calls
`start_module`, only waits for readiness through Runtime Control (`get_readiness`) and then
makes the calls over routes.

The program runs the plan's §5 steps 1-5 and 8:

1. Every instance reaches `ready`.
2. Storage: 1 MiB is put, read back, and compared.
3. Delivery: messages are exchanged both ways with a second node (logosd, hosting the same
   desktop delivery and storage modules), over QUIC, without RLN.
4. rln: the keystore has no registries, and `validate_proof` answers `not_ready`.
5. openmetrics serves storage's and delivery's metrics on 127.0.0.1. The program reads them
   with a plain socket.
8. Storage over the network, at the same time as step 3: the second node's storage uploads a
   32 MiB object of random bytes, so the object is on that node only. The program's storage
   has that node as its one DHT bootstrap node (storage looks a manifest up through the DHT
   only), dials it (TCP and Noise, storage's only transport) and starts the object's download
   before step 3, asking again while the lookup answers `not_found`; the download's progress
   is printed with a timestamp when step 3 begins and ends.
   Then the object is read from the program's own store and compared with the file. Storage
   carries BoringSSL but has no TLS path (its libp2p switch has no QUIC transport at the pin
   lcn-node locks), so delivery's QUIC exchange is the one TLS handshake.

   Isolation (G106):
   - Each library's exports against its own list.
   - Its undefined symbols against the other libraries' exports.
   - Its NEEDED libraries.
   - Which libraries carry their own BoringSSL.
   - The signal dispositions before `create`, after `start`, after the steps, and after
     `destroy`.
   - The open descriptors, the threads, and the descriptor limit.

The build fails when a step fails. Its output is the transcript.

```sh
nix build 'git+https://…/lcn-node?dir=mobile#spike-desktop'
cat result/transcript.txt
```

### Emulator and simulator: `spike-android`, `build-ios-spike`

The same shape, with the SDKs' example modules: M1.7's C++ `greeter_module` and M1.8's Rust
`meter_module` (the Rust template is a skeleton). `spike_mobile_host` links core's phone
build of liblogos_runtime, the two example libraries as their SDKs' phone builds make them,
and `spike_module` built with `-d:spikeMobile`. Each is registered `direct_static` through
its `lcn-common static-table` table. The host runs:

1. The built-in orchestrator (`orch`) starts `spike`, `meter-1` and `greeter-1`; `spike_module`
   initializes and waits for `meter-1` and `greeter-1` via `get_readiness` (no `start_module`).
2. `meter.read` and `greeter.greet` over routes.

Before `create`, after `start`, while running, after the steps and after `destroy` it prints
the signal dispositions 1-31 (and whether they still equal those before `create`), the open
descriptors and threads, and the descriptor limit. The isolation evidence is the desktop's:
each library's exports against its list, its undefined symbols against the others' exports,
and what it needs.

The app-config states `meter-1`'s and `greeter-1`'s primary contracts: the Runtime takes a
route's candidates from the instances' records, so an instance with none is no candidate.
`contract-root --commitment` gives each `logos.schema_commitment` from the contract's CDDL.

Both phones also run the host once under a real policy (`authority.cbor`): the policy is
`capability-authority`, and the Capability Authority that liblogos_runtime links decides every
operation. The built-in orchestrator starts `ca` first, then `spike`, `meter-1` and `greeter-1`.
The policy (`mobile_config.nim`) grants `orch` its `orchestratorNeeds` and `spike` only
`get_readiness` and the two routes (no `start_module`, no `module-execution`).

**Android** (x86_64 Linux with `/dev/kvm`). `spike-android-x86_64` is built with the NDK from
logos-sdk-common's `android-ndk`. It holds the libraries, the two programs, the evidence and
`m22-spike.apk`. The package has no code of its own: its one activity is the platform's
`NativeActivity`, which loads `libspike_app.so` (the probe and the host as functions). The app
`spike-android [DIR]` boots an emulator (API 35, x86_64, logos-sdk-common's `android-sdk`, its
own adb server) and runs the unix-stream probe and the host three ways:

1. as a plain program under `adb shell`, in `/data/local/tmp`;
2. through `run-as`: the app's user, the `runas_app` domain, the app's files directory;
3. in the app's own process, the one the zygote starts for the activity (`untrusted_app`),
   after `pm clear`, so the framework makes the files directory afresh and its mode is shown.
   Two launches, one Runtime each: `transport.cbor` routes `spike_module` to `meter_module`
   over local transport, with the endpoint base the Runtime makes (`WORK/endpoints`, 0700);
   `files-base.cbor` names the files directory itself as the base, to show that the Runtime
   refuses it (the framework makes it 0771). The host lists the endpoint base, its directories
   and its sockets with their modes. `run-android.sh` names each run in `files/go`, through
   `run-as`, once the configuration is in place;
4. under the real policy, as a plain program under `adb shell`.

The probe (`spike_unix_probe.c`) makes the local unix-stream profile's four moves in the
directory it is given: create, validate (the listening state), connect, and the peer check.
The transcript goes to `DIR/transcript.txt`.

```sh
nix build 'git+https://…/lcn-node?dir=mobile#spike-android-x86_64'
nix run 'git+https://…/lcn-node?dir=mobile#spike-android' -- build/spike-android
```

**iOS** (the Mac, with Xcode). Nix does not pin Xcode, so `build-ios-spike [DIR]` is an app. It
runs core's, the Rust SDK's and the C++ SDK's own iOS builds, builds `spike_module` and the
host for the arm64 simulator, prints the evidence, and runs the host in a simulator of its own
(the newest iOS runtime installed), under allow-all and then under the real policy. Run it
with `DEVELOPER_DIR` unset.

```sh
env -u DEVELOPER_DIR nix run 'git+https://…/lcn-node?dir=mobile#build-ios-spike' -- build/spike-ios
```

## Layout

- `flake.nix`: the outputs.
- `nix/spike.nix`: the desktop spike and what the phones share; `nix/spike-android.nix`,
  `nix/spike-ios.nix`: the phones.
- `spike/`: the spike's sources:
  - `spike_module.nim`; `spike_steps_desktop.nim` and one file of calls per desktop module;
    `spike_examples.nim`, the phones' calls; `spike_common.nim`, `spike_docs.nim`;
  - `spike_config.nim`, the desktop app-config; `mobile_config.nim`, the phones';
  - `peer_config.nim`, the second node's daemon config;
  - `contract_root.nim`, a contract's root and schema commitment;
  - `spike_probe.h`, the printouts; `spike_host.c`, the desktop host; `spike_mobile_host.c`,
    the phones' host; `spike_unix_probe.c`, the unix-stream probe;
    `spike_native_activity.c`, the Android activity's entry;
  - `run-desktop.sh`, `run-android.sh`, `run-ios.sh`.
