# Native DXVK and vkd3d-proton DLLs for Wine prefixes, and user registry
# values this config owns there, kept in place by an activation snippet. See
# wine-prefix-dlls.py for the per-file and per-value rules.
{ pkgs, lib }:

let
  # nixpkgs' vkd3d-proton only builds the Linux .so files; the Windows DLLs
  # come from the upstream release.
  vkd3d-proton = pkgs.stdenvNoCC.mkDerivation rec {
    pname = "vkd3d-proton-dlls";
    version = "3.1";
    src = pkgs.fetchurl {
      url = "https://github.com/HansKristian-Work/vkd3d-proton/releases/download/v${version}/vkd3d-proton-${version}.tar.zst";
      hash = "sha256-uF6oIZtxCTo5JJE916rmFyMz3AwGmYPtUQgW1n8CEgs=";
    };
    nativeBuildInputs = [ pkgs.zstd ];
    installPhase = ''
      mkdir -p $out
      cp -r x64 x86 $out/
    '';
  };

  dxvk = pkgs.dxvk.bin;

  dlls =
    lib.concatMap
      (name: [
        { inherit name; dir = "system32"; src = "${dxvk}/x64/${name}"; }
        { inherit name; dir = "syswow64"; src = "${dxvk}/x32/${name}"; }
      ])
      [ "d3d8.dll" "d3d9.dll" "d3d10core.dll" "d3d11.dll" "dxgi.dll" ]
    ++ lib.concatMap
      (name: [
        { inherit name; dir = "system32"; src = "${vkd3d-proton}/x64/${name}"; }
        { inherit name; dir = "syswow64"; src = "${vkd3d-proton}/x86/${name}"; }
      ])
      [ "d3d12.dll" "d3d12core.dll" ];

  spec = { waylandGraphics }: pkgs.writeText "wine-prefix-dlls.json" (builtins.toJSON {
    inherit dlls;
    overrides = [ "d3d8" "d3d9" "d3d10core" "d3d11" "dxgi" "d3d12" "d3d12core" ];
    values = lib.optional waylandGraphics {
      key = "Software\\Wine\\Drivers";
      name = "Graphics";
      value = "wayland";
    };
  });

  tool = pkgs.writers.writePython3 "wine-prefix-dlls" { } (builtins.readFile ./wine-prefix-dlls.py);
in
{
  # Returns activation script text. Runs only for `switch` and `test`
  # (NIXOS_ACTION is set by switch-to-configuration): boot-time activation
  # runs in the initrd, before impermanence has bind-mounted the prefix.
  #
  # waylandGraphics: use Wine's Wayland graphics driver even when X11 is
  # available (Wine's default order is mac,x11,wayland). Turning it off
  # removes the setting only if it still holds what this set.
  mkWinePrefixDlls = { user, group, prefix, waylandGraphics ? false }: ''
    case "''${NIXOS_ACTION:-}" in
      switch|test)
        echo "Setting up Wine DLLs and settings in ${prefix}"
        ${pkgs.util-linux}/bin/setpriv --reuid=${user} --regid=${group} --init-groups \
          ${tool} ${spec { inherit waylandGraphics; }} ${lib.escapeShellArg prefix}
        ;;
    esac
  '';
}
