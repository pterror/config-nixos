# The VTuber setup -- facetracker, VTube Studio and OBS -- as one thing that
# is either on or off: a systemd user target binding one service per part,
# all in one slice.
#
# A part's service is up once its process runs, so a stop always goes
# through the part's own ExecStop. VTube Studio and OBS each have a window
# unit besides, up once Hyprland's config has identified the part's main
# window. They start in order -- facetracker, VTube Studio, its window, OBS,
# its window -- and the target is up once all of them are; they stop
# together, in reverse order, and one of them ending stops them all. A
# failure ends in one notification (vtuber.sh: failed).
#
# While the setup runs, its main windows are parked on a special workspace
# that no key opens; the setup's tray item (vtuber-status.lua) brings them to
# the current workspace and hides them again, and SUPER+C on one of them
# hides them. Parked VTube Studio renders at the rate OBS captures it
# (Hyprland patch hyprland-hidden-window-capture); OBS doesn't wait for
# frame callbacks either way (libobs-opengl/gl-wayland-egl.c sets
# eglSwapInterval 0). The compositor side of that is vtuber-hyprland.lua,
# which the Hyprland config loads as its `vtuber` table.
{
  config,
  lib,
  pkgs,
  utils,
  ...
}:
let
  cfg = config.services.vtuber;
  inherit (cfg) name;

  target = "${name}.target";
  slice = "${name}.slice";
  failedUnit = "${name}-failed@";
  workspace = "special:${name}";
  # Hyprland event (custom>>NAME) the Lua side posts when a window of the
  # setup's programs changes, for the steps that wait on windows.
  windowEvent = "${name}-window";
  # Each stop phase's limit: a part asked its own way gets this long to exit,
  # then SIGTERM gets as long again before SIGKILL.
  stopTimeoutSec = 20;

  vtsAppId = 1325860;

  # `program`: a process runs the part when the basename of its argv[index]
  # is `name` (vtuber.sh: part_check). `dir`: the part's runtime directory,
  # under the setup's. `window`: its window unit.
  facetracker = {
    unit = "${name}-facetracker.service";
    label = "facetracker";
    program = {
      index = 1;
      name = "facetracker.py";
    };
  };
  vts = {
    unit = "${name}-vts.service";
    window = "${name}-vts-window.service";
    label = "VTube Studio";
    dir = "vts";
    # Proton's X11 class for a Steam app.
    class = "steam_app_${toString vtsAppId}";
    program = {
      index = 0;
      name = "VTube Studio.exe";
    };
  };
  obs = {
    unit = "${name}-obs.service";
    window = "${name}-obs-window.service";
    label = "OBS";
    dir = "obs";
    class = "com.obsproject.Studio";
    program = {
      index = 0;
      name = "obs";
    };
  };
  parts = [
    facetracker
    vts
    obs
  ];
  # The setup's units other than the target, in start order, with labels.
  units = [
    {
      inherit (facetracker) unit label;
    }
    {
      inherit (vts) unit label;
    }
    {
      unit = vts.window;
      label = "${vts.label}'s window";
    }
    {
      inherit (obs) unit label;
    }
    {
      unit = obs.window;
      label = "${obs.label}'s window";
    }
  ];

  obsPackage = config.programs.obs-studio.package;

  # OBS's version string (obs_get_version_string) is OBS_VERSION_OVERRIDE
  # when the build sets it, else what `git describe` says in OBS's source
  # tree, which a package build doesn't have.
  obsVersion =
    let
      flag = "-DOBS_VERSION_OVERRIDE=";
      found = lib.findFirst (lib.hasPrefix flag) null (obsPackage.cmakeFlags or [ ]);
    in
    if found == null then
      throw "services.vtuber: can't tell the version OBS shows in its window title: ${obsPackage.name} isn't built with ${flag}"
    else
      lib.removePrefix flag found;

  # Lets the setup make OBS exit without asking for confirmation, which it
  # does while an output is active; OBS has no other local, unauthenticated
  # way to do that (obs-websocket binds every interface). Inert unless the
  # setup passes it a socket path.
  obsControl = pkgs.stdenv.mkDerivation {
    name = "obs-vtuber-control";
    src = ./obs-vtuber-control.cpp;
    dontUnpack = true;
    nativeBuildInputs = [ pkgs.pkg-config ];
    # OBS's own Qt: the plugin runs in OBS's process.
    buildInputs = [
      obsPackage
      pkgs.qt6.qtbase
    ];
    dontWrapQtApps = true;
    buildPhase = ''
      $CXX -std=c++17 -shared -fPIC -O2 -Wall -Werror -o vtuber-control.so $src \
        -I${obsPackage}/include/obs $(pkg-config --cflags --libs Qt6Widgets) \
        -lobs -lobs-frontend-api
    '';
    installPhase = ''
      install -D vtuber-control.so $out/lib/obs-plugins/vtuber-control.so
      mkdir -p $out/share/obs/obs-plugins/vtuber-control
    '';
  };

  # The user's OBS with their plugins, plus the setup's control plugin; the
  # OBS they start themselves doesn't get it.
  obsWithControl = pkgs.wrapOBS.override { obs-studio = obsPackage; } {
    plugins = config.programs.obs-studio.plugins ++ [ obsControl ];
  };


  hyprlandLuaFile = pkgs.replaceVars ./vtuber-hyprland.lua {
    inherit
      name
      workspace
      windowEvent
      slice
      obsVersion
      ;
    vtsClass = vts.class;
    vtsDir = vts.dir;
    obsClass = obs.class;
    obsDir = obs.dir;
  };

  # The setup's state from systemd, and its tray item.
  status = pkgs.replaceVars ./vtuber-status.lua {
    libsystemd = "${lib.getLib config.systemd.package}/lib/libsystemd.so.0";
  };

  vtuber = pkgs.writeShellApplication {
    name = "vtuber";
    runtimeInputs = [
      config.programs.hyprland.package
      config.systemd.package
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gnused
      pkgs.inotify-tools
      pkgs.socat
      pkgs.util-linux
    ];
    text = ''
      SETUP=${lib.escapeShellArg name}
      TARGET=${lib.escapeShellArg target}
      PARTS=(${lib.escapeShellArgs (map (u: u.unit) units)})
      declare -A LABELS=(${
        lib.concatMapStringsSep " " (u: "[${lib.escapeShellArg u.unit}]=${lib.escapeShellArg u.label}") units
      })
      STATUS=(${lib.getExe pkgs.luajit} ${status})
      WINDOW_EVENT=${lib.escapeShellArg windowEvent}
    ''
    + builtins.readFile ./vtuber.sh;
  };

  step = args: utils.escapeSystemdExecArgs ([ "${vtuber}/bin/vtuber" ] ++ args);

  # One of the setup's units, other than the target.
  setupUnit = label: {
    description = "VTuber setup: ${label}";
    # They run in the session's environment, as the user manager has it.
    enableDefaultPath = false;
    partOf = [ target ];
    onFailure = [ "${failedUnit}%n.service" ];
    unitConfig = {
      # Each runs only as part of the setup: one failing to start stops the
      # ones already up.
      StopWhenUnneeded = true;
      RefuseManualStart = true;
    };
  };

  partService =
    p:
    {
      after,
      bindsTo ? [ ],
      serviceConfig,
      environment ? { },
    }:
    lib.recursiveUpdate (setupUnit p.label) {
      inherit bindsTo environment;
      after = [ "graphical-session.target" ] ++ after;
      serviceConfig = {
        Slice = slice;
        Type = "exec";
        TimeoutStopSec = stopTimeoutSec;
      }
      // serviceConfig;
    };

  # A part with a main window: its runtime directory holds what Hyprland's
  # config knows of the part (vtuber-hyprland.lua).
  windowedService =
    p: args:
    partService p (
      args
      // {
        serviceConfig = {
          RuntimeDirectory = "${name}/${p.dir}";
          ExecStartPre = step [
            "part"
            "prepare"
          ];
          ExecStopPost = "-${step [
            "part"
            "release"
          ]}";
        }
        // args.serviceConfig;
      }
    );

  # The part's window unit: up once Hyprland's config has identified the
  # part's main window, however long its first start (VTube Studio in a
  # fresh Proton prefix) takes; `waitBy`: see vtuber.sh: part_wait_window.
  windowUnit =
    p: waitBy:
    lib.recursiveUpdate (setupUnit "${p.label}'s window") {
      after = [ p.unit ];
      bindsTo = [ p.unit ];
      serviceConfig = {
        Slice = slice;
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${step [
          "part"
          "wait-window"
          p.label
          p.class
        ]} %t/${name}/${p.dir} ${waitBy}";
        # The waiting step reports its progress as the unit's status.
        NotifyAccess = "all";
        TimeoutStartSec = "infinity";
        # A stop while it waits ends it with SIGTERM, as stopped.
        SuccessExitStatus = "SIGTERM";
      };
    };
in
{
  options.services.vtuber = {
    enable = lib.mkEnableOption "the VTuber setup";

    name = lib.mkOption {
      type = lib.types.strMatching "[a-z][a-z0-9]*";
      default = "vtuber";
      internal = true;
      description = ''
        The name the setup's units, runtime directories, Hyprland workspace
        and events derive from.
      '';
    };

    cli = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      internal = true;
      description = "The `vtuber` command.";
    };

    hyprlandLuaFile = lib.mkOption {
      type = lib.types.path;
      readOnly = true;
      internal = true;
      description = "Lua file the Hyprland config loads as its global `vtuber` table.";
    };
  };

  config = lib.mkMerge [
    {
      services.vtuber.cli = "${vtuber}/bin/vtuber";
      services.vtuber.hyprlandLuaFile = hyprlandLuaFile;
    }

    (lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = obsPackage != null;
          message = "services.vtuber runs OBS: programs.obs-studio.package must not be null.";
        }
      ];

      environment.systemPackages = [ vtuber ];

      systemd.user.slices.${name} = {
        description = "VTuber setup";
      };

      systemd.user.targets.${name} = {
        description = "VTuber setup: facetracker, VTube Studio and OBS";
        # Up once every unit of the setup is; down as soon as one is.
        bindsTo = map (u: u.unit) units;
        after = map (u: u.unit) units;
        partOf = [ "graphical-session.target" ];
      };

      systemd.user.services."${name}-facetracker" = partService facetracker {
        after = [ ];
        serviceConfig = {
          # The setup's pre-start, as its first part's.
          ExecStartPre = step (
            [
              "part"
              "check"
              (toString vtsAppId)
              vts.label
            ]
            ++ lib.concatMap (p: [
              p.label
              (toString p.program.index)
              p.program.name
            ]) parts
          );
          ExecStart = lib.getExe' pkgs.openseeface "facetracker";
          ExecStop = step [
            "part"
            "stop"
            facetracker.label
          ];
        };
      };

      systemd.user.services."${name}-vts" = windowedService vts {
        after = [ facetracker.unit ];
        bindsTo = [ facetracker.unit ];
        serviceConfig = {
          ExecStart = step [
            "part"
            "launch-vts"
            (toString vtsAppId)
            vts.label
            vts.program.name
            # The FHS environment Steam's own games run in on NixOS.
            (lib.getExe config.programs.steam.package.run)
          ];
          ExecStop = step [
            "part"
            "stop-window"
            vts.label
            (toString stopTimeoutSec)
          ];
        };
      };

      systemd.user.services."${name}-vts-window" = windowUnit vts "windows";

      systemd.user.services."${name}-obs" = windowedService obs {
        # After VTube Studio's window exists: OBS's screen-cast restore token
        # finds the window by class, and prompts if there is none.
        after = [
          facetracker.unit
          vts.window
        ];
        bindsTo = [ vts.window ];
        environment.VTUBER_OBS_CONTROL = "%t/${name}/${obs.dir}/control";
        serviceConfig = {
          ExecStart = utils.escapeSystemdExecArgs [
            (lib.getExe' obsWithControl "obs")
            "--startvirtualcam"
          ];
          ExecStop = step [
            "part"
            "stop-obs"
            obs.label
            (toString stopTimeoutSec)
          ];
          # OBS ends its own child processes; SIGTERM, after its exit request
          # has run out of time, makes it save and quit.
          KillMode = "mixed";
        };
      };

      systemd.user.services."${name}-obs-window" = windowUnit obs "control";

      systemd.user.services.${failedUnit} = {
        description = "VTuber setup: report the failure of %i";
        enableDefaultPath = false;
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${step [ "failed" ]} %i";
        };
      };

      # A StatusNotifierItem, which any bar's tray shows.
      systemd.user.services."${name}-tray" = {
        description = "VTuber setup: tray item";
        enableDefaultPath = false;
        wantedBy = [ "graphical-session.target" ];
        after = [ "graphical-session.target" ];
        partOf = [ "graphical-session.target" ];
        serviceConfig = {
          ExecStart = step [ "tray" ];
          Restart = "on-failure";
        };
      };
    })
  ];
}
