#!/usr/bin/env bash
# run.sh BUNDLE [ROW…]: runs the rows, all of them without a name. Each is a process of its own.
set -euo pipefail
bundle=$1
shift
work=$(mktemp -d /tmp/lcn-rows-XXXXXX)
trap 'rm -rf "$work"' EXIT

# In a Nix build on Linux the store's files belong to `nobody`, and the Runtime refuses such a Module Host [G272].
cp "$bundle/bin/logos-module-host" "$work/logos-module-host"
chmod 0755 "$work/logos-module-host"
lib=$(echo "$bundle"/lib/libprobe_module.*)

red=0
row() { # NAME RULES near|far VALIDITY_MS [late|created] [no-discover]
  local name=$1 rules=$2
  shift 2
  [ -z "$only" ] || [[ " $only " == *" $name "* ]] || return 0
  "$bundle/bin/rows_config" near "$work/$name.cbor" "$work/$name" "$lib" "$work/logos-module-host" "$bundle/rules/$rules.cbor" "$@"
  ended "$name" "$bundle/bin/rows" "$name" "$work/$name.cbor"
}
facade() { # NAME: the provider is in another Runtime, whose operator adds the rules that the app's tool prints
  local name=$1 dir=$work/$1 port
  [ -z "$only" ] || [[ " $only " == *" $name "* ]] || return 0
  port=$(free-port)
  "$bundle/bin/rows_config" two "$dir" "$lib" "$work/logos-module-host" "$bundle/rules/full.cbor" "$port"
  "$bundle/bin/lcn-app-config" provider "$dir/far.cbor" --instance:probe --out:"$dir/probe.provider" >/dev/null
  "$bundle/bin/lcn-app-config" bridge "$bundle/far.bridge" --instance:bridge --runtime:"$(cat "$dir/app.id")" \
    --facade:probe=probe_module,"$dir/probe.provider" --out:"$dir/bridge.cbor" >/dev/null
  "$bundle/bin/rows_config" join "$dir" "$dir/bridge.cbor"
  ended "$name" "$bundle/bin/rows_far" "$name" "$dir/app.cbor" "$dir/far.cbor" "$port"
}
ended() { # NAME COMMAND…
  local name=$1 rc=0
  shift
  "$@" || rc=$?
  if [ $rc = 0 ]; then
    echo "GREEN $name"
  else
    echo "RED $name ($rc)"
    red=1
    for log in "$work/$name"/far-*.txt; do [ ! -f "$log" ] || sed "s|^|$(basename "$log" .txt): |" "$log"; done
  fi
}
only="$*"

row ready                   full  far  600000
row short                   short far  600000
row late                    full  far  600000 late
row created                 full  far  600000 created
row created-no-discover     full  far  600000 created no-discover
row renew                   full  far  20000
row worker                  full  far  600000
row suspended               full  far  600000
row quit-blocking-heed      full  far  600000
row quit-blocking-deaf      full  far  600000
row quit-blocking-suspended full  far  600000
row quit-blocking-near      full  near 600000
row quit-call-heed          full  far  600000
row quit-call-deaf          full  far  600000
row quit-call-suspended     full  far  600000
row quit-call-near          full  near 600000
row quit-call-beside        full  near 600000
row given-up-far            full  far  600000
row given-up-near           full  near 600000
row with-runtime            full  near 600000
facade facade-late
facade facade-lost
facade facade-trust
facade facade-silent
exit $red
