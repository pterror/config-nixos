{
  config,
  inputs,
  lib,
  pkgs,
  ...
}@args:
let
  system = pkgs.stdenv.hostPlatform.system;
  comfyModels = "/mnt/ssd/ai/comfyui-models";
  comfyModelPaths = pkgs.writeText "comfyui-model-paths.yaml" ''
    ssd_models:
      base_path: ${comfyModels}
      is_default: true
      diffusion_models: diffusion_models
      text_encoders: text_encoders
      vae: vae
      loras: loras
    sd_checkpoints:
      base_path: /mnt/ssd/ai/sd
      checkpoints: .
  '';
  comfyMossProfile = pkgs.writeText "comfyui-moss-profile.yaml" ''
    moss_profile:
      custom_nodes: ${comfyModels}/moss-profile/custom_nodes
  '';
  # Use the upstream 1.7.2 backport until the main nixpkgs pin catches up.
  vesktop =
    if lib.versionAtLeast pkgs.vesktop.version "1.7.2" then
      pkgs.vesktop
    else
      inputs.vesktop-pkg-source.legacyPackages.${system}.vesktop;
  # session-desktop's pnpm-lock.yaml is missing an "integrity" field for a
  # GitHub-release tarball dep (@emoji-mart/data), which makes pnpm's
  # frozen-lockfile install refuse to proceed. Skip that verification step.
  session-desktop = pkgs.session-desktop.overrideAttrs (old: {
    postPatch =
      old.postPatch
      + ''
        echo 'verify-store-integrity=false' >> .npmrc
      '';
  });
  # nixpkgs is behind upstream. The icons are let-bound to the nixpkgs
  # version's tag, so they stay at that tag.
  itch = pkgs.itch.overrideAttrs (finalAttrs: old: {
    version = "26.22.0";
    src = pkgs.fetchzip {
      url = "https://github.com/itchio/itch/releases/download/v${finalAttrs.version}/itch-v${finalAttrs.version}-linux-amd64.tar.gz";
      stripRoot = false;
      hash = "sha256-thje9qhdG+WuZs8HD9Fvq+sdIRh69bcaZwnZocJntmc=";
    };
  });
in
{
  imports = [
    ./hardware-configuration.nix
    ./cachix.nix
    ./modules/chub-mirrorer.nix
    ./modules/chub-activity.nix
    ./modules/monitor-brightness.nix
    ./modules/headless-idle.nix
    ./modules/wf-ptrace.nix
    ./modules/steam-libraries.nix
    ./modules/desktop-theme.nix
  ];

  fileSystems."/mnt/nvme" = {
    device = "/dev/disk/by-uuid/62ed3bff-b6e1-4bdc-8853-60ca0e8a24da";
    fsType = "btrfs";
  };

  nixowos.enable = true;
  services.chub-mirrorer = {
    enable = true;
    schedule = "*:00,30";
    extraArgs = [ "--incremental" ];
    wireguardConfig = "/home/me/.config/wireguard/proton-il287.conf";
  };
  services.chub-activity = {
    enable = true;
    schedule = "hourly";
  };
  services.monitor-brightness = {
    enable = true;
    day = 60;
    night = 0;
  };
  # Installs the udev rules OpenRGB needs to reach USB HID controllers
  # (the MSI Mystic Light device) without running as root. SMBus devices
  # like the Corsair RGB DIMMs are already reachable via hardware.i2c.
  services.hardware.openrgb.enable = true;
  services.headless-idle.enable = true;
  documentation.nixos.enable = false;

  nix.settings = {
    cores = 12;
    auto-optimise-store = true;
    substituters = [
      "https://nix-community.cachix.org"
      "https://ai.cachix.org"
      "https://cache.nixos.org"
      "https://numtide.cachix.org"
    ];
    trusted-public-keys = [
      "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
      "ai.cachix.org-1:N9dzRK+alWwoKXQlnn0H6aUx0lU/mspIoz8hMvGvbbc="
      "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
      "numtide.cachix.org-1:2ps1kLBUWjxIneOy1Ik6cQjb41X0iXVXeHigGmycPPE="
    ];
  };

  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 30d";
  };

  environment.persistence = {
    "/persistent" = {
      hideMounts = true;
      directories = [
        "/var/log"
        "/var/lib/bluetooth"
        "/var/lib/docker"
        "/var/lib/nixos"
        "/var/lib/systemd/coredump"
        "/etc/NetworkManager/system-connections"
      ];
      users.me = {
        directories = [
          {
            directory = ".gnupg";
            mode = "0700";
          }
          {
            directory = ".ssh";
            mode = "0700";
          }
          {
            directory = ".local/share/keyrings";
            mode = "0700";
          }
          {
            directory = ".claude";
            mode = "0700";
          }
          {
            directory = ".hermes";
            mode = "0700";
          }
          ".config/qt6ct"
          ".config/quickshell"
          ".config/wallpapers"
          {
            directory = ".config/omf";
            mode = "0700";
          }
          {
            directory = ".config/pipewire";
            mode = "0700";
          }
          ".config/google-chrome"
          ".config/fish"
          ".config/itch"
          ".config/tits"
          ".config/gallery-dl"
          ".mozilla/firefox"
          ".openvscode-server"
          ".aws"
          ".wine"
          ".local/share/pnpm"
          ".local/share/fish"
          ".local/share/omf"
          ".local/share/Steam"
          ".cargo"
          "git"
          "game"
          "Dendron"
        ];
      };
    };
  };

  boot = {
    loader = {
      grub = {
        enable = true;
        device = "nodev";
        efiSupport = true;
        useOSProber = true;
        gfxmodeEfi = "1920x1080";
        memtest86.enable = true;
      };
      efi.canTouchEfiVariables = true;
    };
    kernelPackages = pkgs.linuxPackages_zen;
    extraModprobeConfig = ''
      options rtw89_core disable_ps_mode=Y
    '';
    # Works around a recurring RX 7900 XTX (Navi31/GFX11) hang: an
    # unidentified malformed packet in the command stream wedges the
    # gfx ring, MES/pipe reset can't recover it, and it escalates to a
    # VRAM-wiping MODE1 reset that crashes every GPU client. Disabling
    # GFX11 user-mode queues is the only known workaround; RADV doesn't
    # use them yet, so there's no expected downside.
    # https://ratatoskr.run/amd-gfx/2026/06/17132313/t
    kernelParams = [ "amdgpu.user_queue=0" ];
  };

  qt.enable = true;
  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];
  nixpkgs.config.allowUnfreePredicate =
    pkg:
    builtins.elem (lib.getName pkg) [
      "google-chrome"
      "steam"
      "steam-unwrapped"
      "steam-run"
      "itch"
      "claude-code"
      "vscode"
      "wyldfire"
      "unrar"
    ];
  hardware = {
    rasdaemon.enable = true;
    graphics.enable = true;
    bluetooth = {
      enable = true;
      powerOnBoot = true;
    };
  };
  security.rtkit.enable = true;
  networking = {
    hostName = "pc";
    networkmanager.enable = true;
    firewall = {
      enable = false;
      checkReversePath = false;
    };
  };
  virtualisation.docker.enable = true;
  virtualisation.waydroid = {
    enable = true;
    package = pkgs.waydroid-nftables;
  };

  services = {
    earlyoom.enable = true;
    tailscale.enable = true;
    fwupd.enable = true;
    pipewire = {
      enable = true;
      alsa = {
        enable = true;
        support32Bit = true;
      };
      pulse.enable = true;
    };
    openssh.enable = true;
  };
  programs = {
    fish = import ./programs/fish.nix;
    direnv.enable = true;
    git = import ./programs/git.nix { inherit pkgs; };
    nh = {
      enable = true;
      flake = "/home/me/git/config-nixos";
    };
    hyprland = {
      enable = true;
      withUWSM = true;
      xwayland.enable = true;
      # Drop once https://github.com/hyprwm/Hyprland/discussions/16621 is fixed
      # upstream: with special workspaces open on two monitors, tiled windows
      # get drawn over floating ones.
      #
      # tablet-pad-focus: Hyprland never sends zwp_tablet_pad_v2.enter and
      # broadcasts pad buttons to every client, which segfaults GTK4 clients
      # (NULL surface in gdk_surface_handle_event). Reported upstream as
      # https://github.com/hyprwm/Hyprland/issues/16203, closed unreviewed.
      #
      # rgb-range: the kernel's "Broadcast RGB" Automatic sends limited range for
      # CTA-861 modes, which full-range-only HDMI monitors show washed out, and
      # Hyprland has no way to override it.
      #
      # window-composited: a window counts as drawn only while an enabled,
      # DPMS-on monitor draws it (shown there, mapped, not a hidden or
      # swallowed tab, not fully transparent) and no session lock hides it;
      # monitor rendering selects windows by that same test. render_unfocused,
      # FIFO release and window capture give frames to the windows that aren't
      # drawn. A window counts as shown in the layout (popup and subsurface
      # input, the unmap snapshot) when it is pinned or its own workspace is
      # visible, force-rendered or animating in or out. Offscreen renders
      # release the client buffers they sampled once their GPU work completes.
      # Window capture renders the window regardless of presentation: every
      # live popup, at full alpha, whether or not it accepts input.
      package =
        (pkgs.hyprland.override {
          aquamarine = pkgs.aquamarine.overrideAttrs (old: {
            patches = (old.patches or [ ]) ++ [ ./patches/aquamarine-rgb-range.patch ];
          });
        }).overrideAttrs
          (old: {
            patches = (old.patches or [ ]) ++ [
              ./patches/hyprland-special-overdraw.patch
              ./patches/hyprland-tablet-pad-focus.patch
              ./patches/hyprland-rgb-range.patch
              ./patches/hyprland-window-composited.patch
            ];
          });
    };
    firefox = import ./modules/firefox.nix args;
    steam = {
      enable = true;
      extraPackages = with pkgs; [
        nss
      ];
    };
    neovim = {
      enable = true;
      defaultEditor = true;
      configure = {
        customRC = ''
          :set guicursor=a:ver25
          :set number relativenumber
          highlight Normal ctermbg=NONE guibg=NONE
          augroup user_colors
            autocmd!
            autocmd ColorScheme * highlight Normal ctermbg=NONE guibg=NONE
          augroup END
        '';
      };
    };
    obs-studio = {
      enable = true;
      enableVirtualCamera = true;
    };
  };
  time.timeZone = "Australia/Brisbane";
  users = {
    users = {
      me = {
        hashedPassword = "REDACTED";
        isNormalUser = true;
        extraGroups = [ "wheel" "docker" ];
        shell = pkgs.fish;
      };
      root = {
        initialHashedPassword = "";
        shell = pkgs.fish;
      };
    };
  };
  services.pipewire.extraConfig.pipewire."10-hesuvi" =
    import ./config/pipewire-hesuvi.nix {};

  systemd.packages = with pkgs; [ lact ];
  systemd.services.lactd.wantedBy = [ "multi-user.target" ];
  environment.systemPackages =
    with pkgs;
    [
      cachix
      file
      pcmanfm
      pavucontrol
      google-chrome
      curl
      cava # for quickshell
      qt6.qtmultimedia
      qt6.qtwayland
      qt6.qtquick3d # for rendering 3d models in quickshell
      kdePackages.qt6ct
      xdg-utils
      htop
      bat
      lact
      (pkgs.callPackage ./modules/claude-code.nix {})
      (pkgs.callPackage ./modules/codex.nix {})
      (pkgs.callPackage ./modules/wfhelper.nix {})
      (pkgs.callPackage ./modules/run-game.nix { src = inputs.run-game; })
      (writeShellScriptBin "comfyui" ''
        output=/mnt/ssd/ai/comfyui-output
        configs=(${comfyModelPaths})
        if [[ "''${1:-}" == --profile-moss ]]; then
          if [[ ! -f ${comfyModels}/moss-profile/custom_nodes/moss_step_profile/__init__.py ]]; then
            echo "MOSS profiler missing from ${comfyModels}/moss-profile" >&2
            exit 1
          fi
          export ROCPROFILER_REGISTER_ENABLED=1
          configs+=(${comfyMossProfile})
          shift
        fi
        mkdir -p "$output"
        export HIP_VISIBLE_DEVICES=0
        exec ${lib.getExe (pkgs.callPackage ./modules/comfyui { })} \
          --listen --gpu-only --output-directory "$output" \
          --extra-model-paths-config "''${configs[@]}" "$@"
      '')
      godot
      vesktop
      github-cli
      amdgpu_top
      nixd
      inputs.llm.packages.${system}.serve-gemma
      (inputs.marinara.packages.${system}.marinara-engine.override {
        llama-cpp = inputs.llm.packages.${system}.llama;
        wrapperEnv = inputs.llm.lib.rocmEnv;
        # Marinara prefers the system `claude` anyway.
        bundleClaudeCode = false;
      })
      quickshell
      inputs.hermes-agent.packages.${system}.default
      # The Wayland driver can't show Vulkan presented into a window whose
      # toplevel belongs to another process, which is how CEF's GPU process
      # draws (e.g. the Minecraft Launcher): Wayland subsurfaces can't cross
      # clients. Wine 11.23 added cross-process swapchains for OpenGL only; these
      # local patches (not upstream yet) build on them: 0001 fixes all three
      # remote swapchain resources aliasing one texture, 0002 routes
      # cross-process Vulkan presents through those swapchains.
      (inputs.nix-gaming.packages.${system}.wine-tkg.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ lib.filesystem.listFilesRecursive ./patches/wine-tkg;
      }))
      samba
      keepassxc
      itch
      proton-vpn
      vscode
      openseeface
      yacreader
      kdePackages.dolphin
      kdePackages.kio-extras
      kdePackages.kimageformats
      kdePackages.qtimageformats
      pcmanfm
      gallery-dl
      graphicsmagick
      flatpak
      # session-desktop
      (pkgs.callPackage ./modules/wyldfire.nix {})
      _7zz
      krita
      appimage-run
      llama-cpp-vulkan
      ncdu
      unrar
    ]
    ++ inputs.qti.packages.${system}.qti-all;
  fonts.packages = with pkgs; [
    inputs.unicorn-scribbles-font.packages.${system}.default
    inputs.pointfree-font.packages.${system}.default
    twemoji-color-font
    noto-fonts
    noto-fonts-color-emoji
    noto-fonts-cjk-sans
    nerd-fonts.fantasque-sans-mono
  ];
  environment = {
    pathsToLink = [ "/share/qti" ];
    sessionVariables = {
      QT_QPA_PLATFORMTHEME = "qt6ct";
      QT_WAYLAND_DISABLE_WINDOWDECORATION = "1";
      QSG_USE_SIMPLE_ANIMATION_DRIVER = "0";
      CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS = "1000";
      CLAUDE_CODE_MAX_SUBAGENTS_PER_SESSION = "10000";
    };
  };
  system.activationScripts.me =
    let
      username = "me";
      homeDirectory = "/home/${username}";
      helper = import ./lib/mkUserConfig.nix { inherit pkgs lib; };
      mkCfg = helper.mkUserConfig { inherit username homeDirectory; };
      inherit (import ./lib/wine-prefix-dlls.nix { inherit pkgs lib; }) mkWinePrefixDlls;
      mkWineDlls = prefix: options: mkWinePrefixDlls ({
        user = username;
        group = config.users.users.${username}.group;
        prefix = "${homeDirectory}/${prefix}";
      } // options);
    in
    lib.concatStrings [
      (mkCfg { path = ".config/hypr/hyprland.lua"; config = ./config/hyprland.nix; inherit args; })
      (mkCfg { path = ".config/hypr/hypridle.conf"; config = ./config/hypridle.nix; inherit args; })
      (mkCfg { path = ".config/ghostty/config"; config = ./config/ghostty.nix; inherit args; })
      (mkCfg { path = ".config/fish/functions/fish_prompt.fish"; config = ./config/fish_prompt.nix; inherit args; })
      (mkCfg { path = ".config/fish/functions/fish_right_prompt.fish"; config = ./config/fish_right_prompt.nix; inherit args; })
      (mkCfg { path = ".config/fish/functions/fish_mode_prompt.fish"; config = ./config/fish_mode_prompt.nix; inherit args; })
      (mkCfg { path = ".config/fish/functions/vpn.fish"; config = ./config/fish_vpn.nix; inherit args; })
      (mkCfg { path = ".config/fish/functions/spawn.fish"; config = ./config/fish_spawn.nix; inherit args; })
      (mkCfg { path = ".config/fish/functions/m.fish"; config = ./config/fish_m.nix; inherit args; })
      (mkCfg { path = ".config/fish/functions/cimg.fish"; config = ./config/fish_cimg.nix; inherit args; })
      (mkCfg { path = ".config/fish/functions/cimgc.fish"; config = ./config/fish_cimgc.nix; inherit args; })
      (mkCfg { path = ".config/fish/functions/cimg1.fish"; config = ./config/fish_cimg1.nix; inherit args; })
      (mkWineDlls ".wine" { waylandGraphics = true; })
    ];
  xdg.portal = {
    enable = true;
    config = {
      common.default = [
        "hyprland"
        "gtk"
      ];
    };
    extraPortals = with pkgs; [
      xdg-desktop-portal-gtk
    ];
  };
  system = {
    stateVersion = "23.11"; # initial version. NEVER EVER CHANGE!
  };
}
