{ lib, luajit, wayland, writeShellScriptBin }:
writeShellScriptBin "cinema" ''
  export LD_LIBRARY_PATH=${lib.makeLibraryPath [ wayland ]}
  exec ${luajit}/bin/luajit ${./.}/cinema.lua "$@"
''
