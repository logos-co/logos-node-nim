#!/usr/bin/env bash
# run.sh BUNDLE BRIDGES LOCAL FIRST SECOND: runs the guide's two examples with the programs in BUNDLE. The last three are
# files with the output that the guide gives: of Example 1, and of the two client runs of Example 2. BRIDGES is what
# `lcn-app-config` needs to make the rules that the guide's generator writes by hand.
# The state folders and the port are this run's own; every other argument is the guide's.
set -euo pipefail

[ $# = 5 ] || { echo "run.sh: the guide has $(($# - 2)) outputs of host_app, and not the three of its examples" >&2; exit 1; }
bundle=$1
bridges=$2
work=$(mktemp -d /tmp/lcn-guide-XXXXXX)
server=
finish() {
  [ -z "$server" ] || kill -KILL "$server" 2>/dev/null || true
  rm -rf "$work"
}
trap finish EXIT

# In a Nix build on Linux the store's files belong to `nobody`, and the Runtime refuses such a Module Host [G272].
cp "$bundle/bin/logos-module-host" "$work/logos-module-host"
chmod 0755 "$work/logos-module-host"
case "$(uname -s)" in
  Darwin) ext=dylib ;;
  *) ext=so ;;
esac
port=$(free-port)

# Only the lines of host_app count: the orchestrator's come in any order between them. The events are printed by another
# thread than the results, so the lines are compared without their order.
same() { # NAME PRINTED EXPECTED
  if diff <(grep '^\[host' "$3" | sort) <(grep '^\[host' "$2" | sort); then
    echo "GREEN $1"
  else
    echo "RED $1: < the guide, > this run. All of it:" && cat "$2" && exit 1
  fi
}

# What `lcn-app-config` writes, against what the guide's generator wrote.
needs() { # OUT BRIDGE ARGUMENT…
  local out=$1 bridge=$2
  shift 2
  lcn-app-config bridge "$bridges/$bridge" "$@" --out:"$work/$out" >/dev/null
}

libs=(--counter-lib "$bundle/lib/libcounter_module.$ext" --tally-lib "$bundle/lib/libtally_module.$ext"
  --bridge-rules "$bundle/share/bridge-rules")

"$bundle/bin/gen_config" local --out "$work/local" --state-base "$work/l" "${libs[@]}" \
  --module-host "$work/logos-module-host"
needs tally.cbor near/tally_module.bridge --instance:tally --local:counter=counter
same-rules "$work/local/app-config.cbor" "$bundle/share/bridge-rules/app-bridge.cbor" rules
same-rules "$work/local/app-config.cbor" "$work/tally.cbor" rules
"$bundle/bin/host_app" "$work/local/app-config.cbor" >"$work/1.txt" 2>&1 || { cat "$work/1.txt"; exit 1; }
same "Example 1" "$work/1.txt" "$3"
cat "$work/1.txt"

"$bundle/bin/gen_config" remote --out "$work/remote" --state-base "$work/r" "${libs[@]}" --host 127.0.0.1 --port "$port" |
  tee "$work/remote.txt"
client=$(sed -n 's|^Wrote .*/client/app-config.cbor (Runtime \(.*\))$|\1|p' "$work/remote.txt")
lcn-app-config provider "$work/remote/server/app-config.cbor" --instance:counter --out:"$work/counter.provider" >/dev/null
there=(--runtime:"$client" --facade:counter=counter_module,"$work/counter.provider")
needs app-far.cbor far/app_bridge.bridge --instance:bridge --local:tally=tally "${there[@]}"
needs tally-far.cbor far/tally_module.bridge --instance:tally "${there[@]}"
for module in app tally; do
  same-rules "$work/remote/client/app-config.cbor" "$work/$module-far.cbor" rules
  same-rules "$work/remote/server/app-config.cbor" "$work/$module-far.cbor" operators
done
"$bundle/bin/serve_app" 127.0.0.1 "$port" "$work/remote/server/app-config.cbor" >"$work/server.txt" 2>&1 &
server=$!
for _ in $(seq 300); do
  grep -q '^SERVER_READY' "$work/server.txt" && break
  kill -0 "$server" 2>/dev/null || break
  sleep 0.2
done
grep '^SERVER_READY' "$work/server.txt" || { cat "$work/server.txt"; exit 1; }
for n in 1 2; do
  "$bundle/bin/host_app" "$work/remote/client/app-config.cbor" >"$work/2-$n.txt" 2>&1 || { cat "$work/2-$n.txt"; exit 1; }
done
same "Example 2, the first run" "$work/2-1.txt" "$4"
same "Example 2, the second run" "$work/2-2.txt" "$5"
cat "$work/2-1.txt"

kill -TERM "$server"
wait "$server" || { echo "RED serve_app ended with $?"; cat "$work/server.txt"; exit 1; }
server=
echo "GREEN serve_app ends at SIGTERM"
