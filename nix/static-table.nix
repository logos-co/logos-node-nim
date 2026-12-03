# checks.<system>.static-table (mobile plan M2.1): a Rust module (the Rust SDK's
# meter_module) and a C++ one (the C++ SDK's template greeter_module), each linked into
# one host at build time and registered with the table `lcn-common static-table` wrote
# from its SDK's linker list, are realized `direct_static` with no dlopen or dlsym
# (RUNTIME §13.3, LOADER §3). The host is tests/static_table_host.c.
{
  pkgs,
  lcnCommon, # logos-sdk-common packages.lcn-common
  liblogosRuntime, # logos-core-nim packages.liblogos-runtime
  rustBuilt, # logos-sdk-rust packages.default (lib/libmeter_module)
  rustRendered, # logos-sdk-rust packages.rendered (goldens/meter_module/*.map, *.exports)
  cppModule, # logos-sdk-cpp packages.c6-template-module (lib/libgreeter_module)
  logosSdkCpp, # logos-sdk-cpp packages.logos-sdk-cpp (logos-cpp-gen)
  greeterContract, # the template's greeter_module.cddl
}:
let
  isDarwin = pkgs.stdenv.hostPlatform.isDarwin;
  dylib = pkgs.stdenv.hostPlatform.extensions.sharedLibrary;
  meterBinding = "rust-meter";
in
pkgs.runCommandCC "lcn-node-static-table"
  {
    nativeBuildInputs = [
      pkgs.python3
      pkgs.diffutils
      lcnCommon
      logosSdkCpp
    ]
    ++ (if isDarwin then [ pkgs.darwin.cctools ] else [ pkgs.binutils ]);
  }
  ''
    set -euo pipefail
    mkdir -p work && cd work
    main() {
    echo "== the lists each SDK writes"
    mkdir -p lists gen cppgen
    cp ${rustRendered}/goldens/meter_module/meter_module.map lists/
    cp ${rustRendered}/goldens/meter_module/meter_module.exports lists/
    # [IMPL] The C++ lists as c6-template-module's build renders them (describe, then
    # logos-cpp-gen render); it links with the .exp on macOS and the .map on Linux.
    lcn-common describe --out:cppgen ${greeterContract}
    logos-cpp-gen render cppgen/greeter_module.lcnbd --out:cppgen
    cp cppgen/greeter_module.map cppgen/greeter_module.exp lists/
    for l in lists/*; do echo "-- $l"; cat "$l"; done

    echo "== lcn-common static-table"
    # Rust: the list its library links with on this host, and an explicit binding
    # identifier. C++: the other kind, and the default identifier (the module name).
    ${
      if isDarwin then
        ''
          rust_list=lists/meter_module.exports
          cpp_list=lists/greeter_module.map
          rust_other=lists/meter_module.map
          cpp_other=lists/greeter_module.exp
        ''
      else
        ''
          rust_list=lists/meter_module.map
          cpp_list=lists/greeter_module.exp
          rust_other=lists/meter_module.exports
          cpp_other=lists/greeter_module.map
        ''
    }
    lcn-common static-table --out:gen --module:meter_module --binding:${meterBinding} $rust_list
    lcn-common static-table --out:gen --module:greeter_module $cpp_list
    lcn-common logos-runtime --out:gen
    lcn-common logos-types --out:gen
    # Each module's other list names the same table.
    lcn-common static-table --out:other-rust --module:meter_module --binding:${meterBinding} $rust_other
    lcn-common static-table --out:other-cpp --module:greeter_module $cpp_other
    diff <(sed 1d gen/meter_module_static.c) <(sed 1d other-rust/meter_module_static.c)
    diff <(sed 1d gen/greeter_module_static.c) <(sed 1d other-cpp/greeter_module_static.c)
    echo "the .exports/.exp and .map lists give the same tables"
    cat gen/meter_module_static.c gen/greeter_module_static.c

    echo "== a foreign name is refused"
    printf '{\n  global:\n    logos_meter_module_MODULE_name;\n    ffi_hash;\n  local: *;\n};\n' > lists/foreign.map
    if lcn-common static-table --out:refused --module:meter_module lists/foreign.map; then
      echo "a foreign name was accepted"; exit 1
    fi
    test ! -e refused

    echo "== the host"
    cp ${../tests/static_table_host.c} host.c
    for f in gen/meter_module_static.c gen/greeter_module_static.c host.c; do
      cc -std=c11 -Wall -Werror -I gen -c "$f" -o "$(basename "$f" .c).o"
    done
    cc -o host host.o meter_module_static.o greeter_module_static.o \
      -L${liblogosRuntime}/lib -L${rustBuilt}/lib -L${cppModule}/lib \
      -llogos_runtime -lmeter_module -lgreeter_module \
      -Wl,-rpath,${liblogosRuntime}/lib -Wl,-rpath,${rustBuilt}/lib -Wl,-rpath,${cppModule}/lib
    ${if isDarwin then "otool -L host" else "readelf -d host | grep -E 'NEEDED|RUNPATH'"}
    echo "host's undefined symbols that load or look up code (none expected):"
    if nm -u host | grep -E 'dlopen|dlsym'; then exit 1; fi
    echo "  none"
    echo "host's undefined symbols from the module libraries:"
    nm -u host | grep -E 'logos_(meter|greeter)_module_' | sed 's/^/  /'

    run() { # name orchestration meter-binding greeter-binding tables...
      local name=$1 orch=$2 mb=$3 gb=$4; shift 4
      local base=$PWD/runs/$name
      mkdir -p $base
      echo "== run $name: orchestration $orch"
      python3 ${../tests/static_table_cbor.py} config $base/config.cbor $base $orch $mb $gb
      local code=0
      # [IMPL] libmeter_module's install name on macOS is the path cargo built it at,
      # so dyld finds it by its leaf name.
      ${
        if isDarwin then "DYLD_LIBRARY_PATH=${rustBuilt}/lib " else ""
      }M2_STORE=$base/store ./host $base/config.cbor $base/after-start.cbor "$@" || code=$?
      echo "host exit $code"
      if [ -e $base/after-start.cbor ]; then
        echo "runtime-state.cbor after start:"
        python3 ${../tests/static_table_cbor.py} state $base/after-start.cbor | sed 's/^/  /'
      fi
      return $code
    }
    run rust meter-1 ${meterBinding} greeter_module meter greeter
    python3 ${../tests/static_table_cbor.py} state runs/rust/after-start.cbor | grep '^instance meter-1: .*, state ready,' > /dev/null
    run cpp greeter-1 ${meterBinding} greeter_module meter greeter
    python3 ${../tests/static_table_cbor.py} state runs/cpp/after-start.cbor | grep '^instance greeter-1: .*, state ready,' > /dev/null
    # Control: the configuration names a binding nobody registered; realization fails.
    code=0
    run unregistered meter-1 not-registered greeter_module meter greeter || code=$?
    test $code -eq 3
    echo "STATIC_TABLE_OK"
    }
    main 2>&1 | tee transcript.txt
    grep -q '^STATIC_TABLE_OK$' transcript.txt
    mkdir -p $out
    cp -r transcript.txt gen lists runs $out/
  ''
