# nixpkgs' Steam FHS env only carries what the Steam client needs outside its
# own runtime; games started through steam-run get no Steam Runtime, so they
# see only these libraries. steam-run is built from programs.steam.package, so
# Steam and steam-run share this set.
#
# The list is the game-facing libraries (windowing, GL, toolkits, SDL, media)
# shipped by the Steam Runtime 1 'scout' (steam-runtime.tar.xz,
# 1.0.20261021.266054) and/or Steam Runtime 3 'sniper'
# (com.valvesoftware.SteamRuntime.Platform-amd64,i386-sniper-runtime.mtree.gz,
# 3.0.20261110.268881) that the env lacked, restricted to those nixpkgs builds
# with the same soname.
{ pkgs, ... }:
{
  programs.steam.package = pkgs.steam.override {
    # Called once per architecture (multiPkgs), so take packages from `p`.
    extraLibraries =
      p: with p; [
        libice
        libsm
        libxaw
        libxcomposite
        libxmu
        libxscrnsaver
        libxt
        libxtst

        libGLU
        freeglut

        gtk3
        at-spi2-core

        SDL
        SDL_image
        SDL_mixer
        SDL_ttf
        SDL2
        SDL2_image
        SDL2_mixer
        SDL2_net
        SDL2_ttf
        sdl3
        sdl3-image
        sdl3-mixer
        sdl3-net
        sdl3-ttf
        # dlopened by SDL for Wayland window decorations
        libdecor

        libvdpau

        # libcrypt.so.1
        libxcrypt-legacy

        # Not loaded by games directly; needed by libraries that upstream
        # AppImages (Gargoyle, QTads, qSpider) expect from the host.
        libgpg-error
      ];
    # 64-bit only: those AppImages are 64-bit, and the i686 e2fsprogs isn't in
    # the binary cache (its test suite hangs when built locally).
    extraPkgs =
      p: with p; [
        # libcom_err.so.2
        e2fsprogs
      ];
  };
}
