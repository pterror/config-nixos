{
  config,
  pkgs,
  inputs,
  ...
}:
let
  system = pkgs.stdenv.hostPlatform.system;
  mod = "SUPER";
  screenshot = "${inputs.qti.packages.${system}.qti}/bin/qti --path ${
    inputs.qti.packages.${system}.qti-app-screenshot-editor
  }/share/qti/screenshot-editor/screenshot-editor.qml";
  quickshell = "${pkgs.quickshell}/bin/quickshell";
  browser = "${pkgs.firefox}/bin/firefox";
  terminal = "${pkgs.ghostty}/bin/ghostty";
  file-browser = "${pkgs.pcmanfm}/bin/pcmanfm";
  # Toggles all RGB off/on. Saves whatever the lighting was set to before
  # blacking it out, so restoring does not need a hardcoded profile.
  rgb-toggle = "${
    pkgs.writeShellApplication {
      name = "rgb-toggle";
      runtimeInputs = [
        pkgs.openrgb
        pkgs.coreutils
      ];
      text = ''
        set -uo pipefail
        state="''${XDG_RUNTIME_DIR:-/tmp}/rgb-toggle-state"
        profile="rgb-toggle-restore"

        # Setting a color without --device only affects one controller --
        # the GUI's "apply all devices" button exists for the same reason.
        # So enumerate and drive each device explicitly.
        blackout() {
          local count i
          count=$(openrgb --list-devices 2>/dev/null | grep -cE '^[0-9]+:')
          [ "$count" -gt 0 ] || return 1
          for i in $(seq 0 $((count - 1))); do
            openrgb --device "$i" --mode direct --color 000000 >/dev/null 2>&1 \
              || openrgb --device "$i" --color 000000 >/dev/null 2>&1 \
              || true
          done
        }

        if [ "$(cat "$state" 2>/dev/null)" = "off" ]; then
          openrgb --profile "$profile" >/dev/null 2>&1 || true
          echo on > "$state"
        else
          # Best effort -- if the save fails the lighting can still be
          # restored by hand from the GUI.
          openrgb --save-profile "$profile" >/dev/null 2>&1 || true
          blackout
          echo off > "$state"
        fi
      '';
    }
  }/bin/rgb-toggle";
  vtuber = config.services.vtuber;
  lens = pkgs.replaceVars ./hyprland-lens.lua { shader = ./hyprland-lens.frag; };
  cinema = pkgs.replaceVars ./cinema/hyprland.lua {
    cinema = "${pkgs.callPackage ./cinema { }}/bin/cinema";
  };
in
''
  -- Commands are JSON-quoted by Nix, which also provides valid Lua strings.
  hl.on("hyprland.start", function()
    hl.exec_cmd(${builtins.toJSON quickshell})
    hl.exec_cmd("${pkgs.hypridle}/bin/hypridle")
    hl.exec_cmd("${pkgs.hyprsunset}/bin/hyprsunset")
    -- Password prompts for polkit, including wfhelper.
    hl.exec_cmd("${pkgs.hyprpolkitagent}/libexec/hyprpolkitagent")
    -- Solar elevation helper from modules/monitor-brightness.nix.
    hl.exec_cmd("hyprsunset-solar")
  end)

  hl.env("QT_QPA_PLATFORM", "wayland")
  hl.env("XDG_SESSION_TYPE", "wayland")

  hl.monitor({ output = "DP-2", mode = "1920x1080@199.98", position = "0x0", scale = "auto" })
  hl.monitor({ output = "DP-3", mode = "1920x1080@199.98", position = "1920x0", scale = "auto" })
  hl.monitor({ output = "HDMI-A-1", mode = "preferred", position = "3840x0", scale = "auto", rgb_range = "full" })

  hl.device({
    name = "wacom-intuos-s-pen",
    output = "DP-3",
    region_size = { 1728, 1080 },
    region_position = { 96, 0 },
  })

  local curves = {
    linear = { 0, 0, 1, 1 },
    md3_standard = { 0.2, 0, 0, 1 },
    md3_decel = { 0.05, 0.7, 0.1, 1 },
    md3_accel = { 0.3, 0, 0.8, 0.15 },
    overshot = { 0.05, 0.9, 0.1, 1.1 },
    crazyshot = { 0.1, 1.5, 0.76, 0.92 },
    hyprnostretch = { 0.05, 0.9, 0.1, 1.0 },
    menu_decel = { 0.1, 1, 0, 1 },
    menu_accel = { 0.38, 0.04, 1, 0.07 },
    easeInOutCirc = { 0.85, 0, 0.15, 1 },
    easeOutCirc = { 0, 0.55, 0.45, 1 },
    easeOutExpo = { 0.16, 1, 0.3, 1 },
    softAcDecel = { 0.26, 0.26, 0.15, 1 },
    md2 = { 0.4, 0, 0.2, 1 },
  }
  for name, p in pairs(curves) do
    hl.curve(name, { type = "bezier", points = { { p[1], p[2] }, { p[3], p[4] } } })
  end

  local animations = {
    { "windows", 3, "md3_decel", "popin 60%" },
    { "windowsIn", 3, "md3_decel", "popin 60%" },
    { "windowsOut", 3, "md3_accel", "popin 60%" },
    { "border", 10, "default" },
    { "fade", 3, "md3_decel" },
    { "layersIn", 3, "menu_decel", "slide" },
    { "layersOut", 1.6, "menu_accel" },
    { "fadeLayersIn", 3, "menu_decel" },
    { "fadeLayersOut", 1.6, "menu_accel" },
    { "workspaces", 7, "menu_decel", "slidefade 20%" },
    { "specialWorkspace", 3, "md3_decel", "slidevert" },
  }
  for _, a in ipairs(animations) do
    hl.animation({ leaf = a[1], enabled = true, speed = a[2], bezier = a[3], style = a[4] })
  end

  hl.config({
    cursor = { no_hardware_cursors = 1 },
    decoration = {
      rounding = 10,
      blur = { enabled = false, size = 3, passes = 3, vibrancy = 0.169600 },
      shadow = { enabled = false, range = 4, render_power = 3 },
      dim_special = 0.700000,
    },
    dwindle = { smart_split = true },
    general = { border_size = 0 },
    -- new_float_force_onscreen: the screenshot overlay spans all monitors.
    misc = { disable_hyprland_logo = true, disable_splash_rendering = true, vrr = true, new_float_force_onscreen = 0 },
  })

  local mod = "${mod}"
  local shortcuts = {
    XF86AudioRaiseVolume = "quickshell:audio:volume_up",
    XF86AudioLowerVolume = "quickshell:audio:volume_down",
    XF86AudioMute = "quickshell:audio:toggle_mute",
    XF86AudioMicMute = "quickshell:audio:toggle_mic_mute",
    XF86AudioPlay = "quickshell:media:play_pause",
    XF86AudioStop = "quickshell:media:pause",
    XF86AudioPrev = "quickshell:media:previous",
    XF86AudioNext = "quickshell:media:next",
  }
  for key, shortcut in pairs(shortcuts) do
    hl.bind(key, hl.dsp.global(shortcut))
  end

  -- Hyprland draws pinned floating windows above fullscreen and special workspaces.
  local screenshot = hl.dsp.exec_cmd(${builtins.toJSON screenshot}, {
    float = true, pin = true, monitor = "DP-3", move = { -1920, 0 }, size = { 5760, 1080 }, no_anim = true,
  })
  hl.bind("Print", screenshot)
  hl.bind(mod .. " + SHIFT + S", screenshot)
  hl.bind(mod .. " + Tab", hl.dsp.global("quickshell:workspaces_overview:toggle"))
  hl.bind("ALT + Tab", hl.dsp.global("quickshell:window_switcher:next"))
  hl.bind("ALT + SHIFT + Tab", hl.dsp.global("quickshell:window_switcher:previous"))
  hl.bind("ALT + Escape", hl.dsp.global("quickshell:window_switcher:cancel"), { non_consuming = true })
  -- Key codes, for the left and right Alt: a bind by name doesn't fire while Tab is still down.
  for _, key in ipairs({ "code:64", "code:108" }) do
    hl.bind("ALT + " .. key, hl.dsp.global("quickshell:window_switcher:accept"), {
      release = true, transparent = true, non_consuming = true, ignore_mods = true,
    })
  end
  hl.bind(mod .. " + comma", hl.dsp.global("quickshell:settings:open"))
  hl.bind(mod .. " + L", hl.dsp.global("quickshell:wlogout:toggle"))
  hl.bind(mod .. " + SHIFT + M", hl.dsp.global("quickshell:motion:toggle_reduced_motion"))
  hl.bind(mod .. " + grave", hl.dsp.global("quickshell:info_osd:hold"))
  hl.bind(mod .. " + A", hl.dsp.exec_cmd(${builtins.toJSON browser}))
  hl.bind(mod .. " + Q", hl.dsp.exec_cmd(${builtins.toJSON terminal}))
  hl.bind(mod .. " + E", hl.dsp.exec_cmd(${builtins.toJSON file-browser}))
  hl.bind(mod .. " + D", hl.dsp.exec_cmd("headless-dpms-toggle"))
  hl.bind(mod .. " + F", hl.dsp.exec_cmd(${builtins.toJSON rgb-toggle}))
  hl.bind(mod .. " + SHIFT + D", hl.dsp.exec_cmd("headless-toggle"))
''
+ (
  if vtuber.enable then
    ''
      vtuber = dofile(${builtins.toJSON "${vtuber.hyprlandLuaFile}"})
      hl.bind(mod .. " + SHIFT + A", hl.dsp.exec_cmd(${builtins.toJSON "${vtuber.cli} toggle"}))
      hl.bind(mod .. " + C", vtuber.close_or_hide)
    ''
  else
    ''
      hl.bind(mod .. " + C", hl.dsp.window.close())
    ''
)
+ ''
  hl.bind(mod .. " + M", hl.dsp.exit())
  hl.bind(mod .. " + V", hl.dsp.window.float({ action = "toggle" }))
  hl.bind(mod .. " + space", hl.dsp.global("quickshell:launcher:toggle"))
  hl.bind(mod .. " + P", hl.dsp.window.pseudo())
  hl.bind(mod .. " + Z", hl.dsp.workspace.toggle_special("magic"))
  hl.bind(mod .. " + SHIFT + Z", hl.dsp.window.move({ workspace = "special:magic" }))
  hl.bind(mod .. " + X", hl.dsp.workspace.toggle_special("magic2"))
  hl.bind(mod .. " + SHIFT + X", hl.dsp.window.move({ workspace = "special:magic2" }))
  for _, direction in ipairs({ "left", "right", "up", "down" }) do
    hl.bind(mod .. " + " .. direction, hl.dsp.focus({ direction = direction }))
    hl.bind(mod .. " + SHIFT + " .. direction, hl.dsp.window.move({ direction = direction }))
  end
  hl.bind(mod .. " + mouse_down", hl.dsp.focus({ workspace = "e+1" }))
  hl.bind(mod .. " + mouse_up", hl.dsp.focus({ workspace = "e-1" }))

  -- Cinema replaces the workspace wheel bindings.
  dofile(${builtins.toJSON "${cinema}"})

  dofile(${builtins.toJSON "${lens}"})

  for i = 1, 10 do
    local key = i % 10
    hl.bind(mod .. " + " .. key, hl.dsp.focus({ workspace = i, on_current_monitor = true }))
    hl.bind(mod .. " + SHIFT + " .. key, hl.dsp.window.move({ workspace = i }))
  end
  hl.bind(mod .. " + mouse:272", hl.dsp.window.drag(), { mouse = true })
  hl.bind(mod .. " + mouse:273", hl.dsp.window.resize(), { mouse = true })

  for _, workspace in ipairs({ "w[tv1]", "f[1]" }) do
    hl.window_rule({
      name = "no-gaps-" .. workspace,
      match = { float = false, workspace = workspace },
      border_size = 0,
      rounding = 0,
    })
    hl.workspace_rule({ workspace = workspace, gaps_out = 0, gaps_in = 0 })
  end
''
