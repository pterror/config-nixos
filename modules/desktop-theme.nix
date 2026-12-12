# Dark theme, cursor and UI font for every app, without per-user files.
# GTK on Wayland, Qt, Electron and the XDG settings portal read the dconf keys;
# GTK under X11 reads /etc/xdg/gtk-*/settings.ini; X cursors (Xwayland, Wine)
# and Hyprland read XCURSOR_*.
{ inputs, lib, pkgs, ... }:
let
  system = pkgs.stdenv.hostPlatform.system;
  cursor = {
    name = "miku-cursor";
    package = inputs.miku-cursor.packages.${system}.default;
    size = 24;
  };
  font = "Unicorn Scribbles 10";
  # GTK3's built-in theme; prefer-dark below makes it dark. "Adwaita-dark" only
  # exists with gnome-themes-extra, and GTK3 falls back to light when it's missing.
  gtkTheme = "Adwaita";
  gtkSettings = ''
    [Settings]
    gtk-theme-name=${gtkTheme}
    gtk-application-prefer-dark-theme=1
    gtk-font-name=${font}
    gtk-cursor-theme-name=${cursor.name}
    gtk-cursor-theme-size=${toString cursor.size}
  '';
in
{
  programs.dconf = {
    enable = true;
    profiles.user.databases = [
      {
        settings."org/gnome/desktop/interface" = {
          color-scheme = "prefer-dark";
          gtk-theme = gtkTheme;
          font-name = font;
          cursor-theme = cursor.name;
          cursor-size = lib.gvariant.mkInt32 cursor.size;
        };
      }
    ];
  };

  environment.etc."xdg/gtk-3.0/settings.ini".text = gtkSettings;
  environment.etc."xdg/gtk-4.0/settings.ini".text = gtkSettings;

  environment.systemPackages = [ cursor.package ];
  environment.sessionVariables = {
    XCURSOR_THEME = cursor.name;
    XCURSOR_SIZE = toString cursor.size;
  };
}
