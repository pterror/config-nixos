{
  lib,
  stdenv,
  fetchFromGitHub,
  python312,
  replaceVars,
  runCommand,
  writeTextFile,
  zlib,
  zstd,
}:
let
  version = "0.47.0";

  # Each script is also sourced by the others, so every one carries the store
  # paths it needs as assignments ahead of its own body.
  prependSet =
    name: attrs: scriptPath:
    writeTextFile {
      inherit name;
      executable = true;
      text = ''
        #!/usr/bin/env bash
        ${lib.concatStringsSep "\n" (lib.mapAttrsToList (k: v: "${k}=\"${v}\"") attrs)}

        ${builtins.readFile scriptPath}
      '';
    };

  comfyuiSrc = fetchFromGitHub {
    owner = "Comfy-Org";
    repo = "ComfyUI";
    rev = "v${version}";
    hash = "sha256-QWYSGxazZydnoVslORYRSU+YsD59naaCoBOLVueTIXA=";
  };

  # Only the interpreter is used: the launcher creates a venv from it without
  # system site-packages and pip-installs torch and everything else there.
  python = python312;

  modelDownloaderDir = ./src/custom_nodes/model_downloader;
  persistenceScript = ./src/persistence/persistence.py;
  persistenceMainScript = ./src/persistence/main.py;

  # custom_nodes.json is maintained by scripts/bump-nodes.sh.
  customNodesDir = runCommand "comfy-ui-custom-nodes" { } (
    ''
      mkdir -p $out
    ''
    + lib.concatMapStrings (
      n:
      ''
        cp -r ${
          fetchFromGitHub {
            inherit (n)
              owner
              repo
              rev
              hash
              ;
          }
        } $out/${n.name}
        chmod -R u+w $out/${n.name}
      ''
      + lib.optionalString (n.name == "ComfyUI-Manager") ''
        substituteInPlace "$out/${n.name}/glob/manager_server.py" \
          --replace-fail "await core.unified_manager.reload('remote', dont_wait=False)" \
                         "await core.unified_manager.reload('cache', dont_wait=False)"
      ''
    ) (lib.importJSON ./custom_nodes.json)
  );

  libPath = lib.makeLibraryPath [
    stdenv.cc.cc
    zstd
    zlib
  ];

  scripts = lib.mapAttrs (name: args: prependSet name args.vars args.src) {
    "config.sh" = {
      vars = {
        PYTHON_ENV = python;
        COMFYUI_SRC = comfyuiSrc;
        MODEL_DOWNLOADER_DIR = modelDownloaderDir;
        CUSTOM_NODES_SRC = customNodesDir;
        PERSISTENCE_SCRIPT = persistenceScript;
        PERSISTENCE_MAIN_SCRIPT = persistenceMainScript;
      };
      src = replaceVars ./scripts/config.sh {
        pythonEnv = python;
        inherit
          comfyuiSrc
          modelDownloaderDir
          persistenceScript
          persistenceMainScript
          ;
      };
    };
    "logger.sh" = {
      vars.PYTHON_ENV = python;
      src = ./scripts/logger.sh;
    };
    "install.sh" = {
      vars = {
        PYTHON_ENV = python;
        CUSTOM_NODES_SRC = customNodesDir;
      };
      src = ./scripts/install.sh;
    };
    "persistence.sh" = {
      vars.PYTHON_ENV = python;
      src = ./scripts/persistence.sh;
    };
    "runtime.sh" = {
      vars.PYTHON_ENV = python;
      src = ./scripts/runtime.sh;
    };
    "launcher.sh" = {
      vars = {
        PYTHON_ENV = python;
        COMFYUI_SRC = comfyuiSrc;
        MODEL_DOWNLOADER_DIR = modelDownloaderDir;
        CUSTOM_NODES_SRC = customNodesDir;
        PERSISTENCE_SCRIPT = persistenceScript;
        PERSISTENCE_MAIN_SCRIPT = persistenceMainScript;
        LIB_PATH = libPath;
      };
      src = replaceVars ./scripts/launcher.sh { inherit libPath; };
    };
  };
in
# launcher.sh looks for its siblings in ../share/comfy-ui/scripts when run from bin/.
runCommand "comfy-ui-${version}"
  {
    meta = {
      description = "ComfyUI launcher that installs into ~/.config/comfy-ui";
      homepage = "https://github.com/Comfy-Org/ComfyUI";
      license = lib.licenses.gpl3;
      platforms = lib.platforms.linux;
      mainProgram = "comfy-ui";
    };
  }
  ''
    mkdir -p $out/bin $out/share/comfy-ui/scripts
    ${lib.concatStrings (
      lib.mapAttrsToList (name: script: ''
        cp ${script} $out/share/comfy-ui/scripts/${name}
      '') scripts
    )}
    patchShebangs $out/share/comfy-ui/scripts
    ln -s $out/share/comfy-ui/scripts/launcher.sh $out/bin/comfy-ui
  ''
