# Cinema

Cinema dims individual displays in software. The dimming surfaces pass mouse and touch input through. Monitor hardware brightness stays at its existing setting. A software brightness of 100% uses that setting directly.

It needs a Wayland session offering layer shell, viewporter, and named outputs. The application is LuaJIT code. It calls the standard Wayland client library and Linux APIs through LuaJIT FFI.

Run `cinema list` to see connected displays, or `cinema --help` for commands. Use `cinema off` to clear all dimming and `cinema stop` to clear it and exit the background process.

## Bindings

`hyprland.lua` uses Super+wheel for 10% steps, adds Shift for 1%, and binds Super+Alt+C to toggle dimming around the display under the pointer. The display under the pointer stays at normal brightness and the others are adjusted. Moving the pointer between displays keeps the existing dimming arrangement.

It suspends the scroll-bind cooldown while the Cinema scroll modifiers are held so wheel ticks go to Cinema. `config/hyprland.nix` loads it after the workspace wheel bindings, which it replaces.
