{
  description = "Local LLM inference via llama.cpp + ROCm / Vulkan (7900 XTX)";

  inputs.nixpkgs.url = "nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs {
        inherit system;
        config.allowUnfree = true;
      };

      llama = pkgs.llama-cpp.override { rocmSupport = true; };
      llama-vulkan = pkgs.llama-cpp.override { rocmSupport = false; vulkanSupport = true; };

      rocmEnv = {
        # RDNA3 (gfx1100) is not always auto-detected by ROCm
        HSA_OVERRIDE_GFX_VERSION = "11.0.0";
        # Prevents occasional hangs on RDNA3
        HSA_ENABLE_SDMA = "0";
        # Restrict HIP to GPU only — CPU appears as a ROCm HSA agent otherwise
        HIP_VISIBLE_DEVICES = "0";
      };

      mkServer = { name, port, ctxSize, parallel ? 2, extraArgs ? "", defaultModel ? null, backend ? llama }:
        pkgs.writeShellScriptBin "serve-${name}" ''
          ${pkgs.lib.optionalString (backend == llama) ''
          export HSA_OVERRIDE_GFX_VERSION=${rocmEnv.HSA_OVERRIDE_GFX_VERSION}
          export HSA_ENABLE_SDMA=${rocmEnv.HSA_ENABLE_SDMA}
          export HIP_VISIBLE_DEVICES=${rocmEnv.HIP_VISIBLE_DEVICES}
          ''}
          ${pkgs.lib.optionalString (defaultModel != null) ''
            if [ "$#" -eq 0 ] && [ -z "''${LLM_MODEL_PATH:-}" ]; then
              set -- ${pkgs.lib.escapeShellArg defaultModel}
            fi
          ''}
          model="''${LLM_MODEL_PATH:-''${1:?}}"
          exec ${backend}/bin/llama-server \
            --model "$model" \
            --n-gpu-layers 999 \
            --ctx-size ${toString ctxSize} \
            --parallel ${toString parallel} \
            --flash-attn on \
            --no-context-shift \
            ${extraArgs} \
            --host 127.0.0.1 \
            --port ${toString port}
        '';

      # Qwen3-35B-A3B: Q4_K_S (~20GB weights), ~3.5GB KV headroom
      # ctx 8192 uses ~3.1GB KV — safe with compositor overhead
      serve-qwen = mkServer { name = "qwen"; port = 8080; ctxSize = 8192; parallel = 1; };

      # Gemma 4 26B-A4B: Q4_K_S (~16.4GB weights). SWA (5:1 local:global) keeps
      # KV small — only global layers scale with ctx, so 128k fits easily.
      serve-gemma = mkServer {
        name = "gemma";
        backend = llama-vulkan;
        # Explicit selection prevents silent CPU fallback if Vulkan cannot load.
        extraArgs = "--device Vulkan0";
        port = 8081;
        ctxSize = 131072;
        parallel = 1;
        defaultModel = "/home/me/ai/llm/gemma-4-26B-A4B-it-UD-Q4_K_S.gguf";
      };

      # Gemma 4 31B dense: UD-Q4_K_XL (~18.8GB weights). Measured at 32k ctx:
      # ~23.6GB VRAM total with the desktop, ~27 tok/s generation.
      # Same port as serve-gemma: they don't both fit in VRAM, so run one at a time.
      serve-gemma31 = mkServer {
        name = "gemma31";
        backend = llama-vulkan;
        # Each SWA checkpoint is ~800 MiB of host RAM here, so the default of 32 allows 25 GiB.
        # 12 is ~9.4 GiB, about what 32 come to for serve-gemma (~300 MiB each).
        extraArgs = "--device Vulkan0 --ctx-checkpoints 12";
        port = 8081;
        ctxSize = 32768;
        parallel = 1;
        defaultModel = "/home/me/ai/llm/gemma-4-31B-it-UD-Q4_K_XL.gguf";
      };

    in {
      lib = { inherit rocmEnv; };

      packages.${system} = {
        inherit llama llama-vulkan serve-qwen serve-gemma serve-gemma31;
        default = llama;
      };

      apps.${system} = {
        serve-qwen  = { type = "app"; program = "${serve-qwen}/bin/serve-qwen"; };
        serve-gemma = { type = "app"; program = "${serve-gemma}/bin/serve-gemma"; };
        serve-gemma31 = { type = "app"; program = "${serve-gemma31}/bin/serve-gemma31"; };
      };

      devShells.${system}.default = pkgs.mkShell {
        packages = [ llama serve-qwen serve-gemma serve-gemma31 ];
        env = rocmEnv;
      };
    };
}
