{
  inputs = {
    nixpkgs.url = "nixpkgs/nixos-unstable";
    pipewire-screenaudio.url = "github:IceDBorn/pipewire-screenaudio";
    pipewire-screenaudio.inputs.nixpkgs.follows = "nixpkgs";
    nixowos.url = "github:yunfachi/nixowos";
    nixowos.inputs.nixpkgs.follows = "nixpkgs";
    impermanence.url = "github:nix-community/impermanence";
    qti.url = "git+https://github.com/pterror/qti?submodules=1";
    qti.inputs.nixpkgs.follows = "nixpkgs";
    nix-gaming.url = "github:fufexan/nix-gaming";
    # wine-tkg is patched locally, so nix-gaming's binary cache never applies;
    # following avoids a second copy of every library wine links against.
    nix-gaming.inputs.nixpkgs.follows = "nixpkgs";
    llm.url = "path:./flakes/llm";
    llm.inputs.nixpkgs.follows = "nixpkgs";
    marinara.url = "path:./flakes/marinara";
    marinara.inputs.nixpkgs.follows = "nixpkgs";
    unicorn-scribbles-font.url = "path:./flakes/unicorn-scribbles-font";
    unicorn-scribbles-font.inputs.nixpkgs.follows = "nixpkgs";
    pointfree-font.url = "path:./flakes/pointfree-font";
    pointfree-font.inputs.nixpkgs.follows = "nixpkgs";
    string-literal-font.url = "path:./flakes/string-literal-font";
    string-literal-font.inputs.nixpkgs.follows = "nixpkgs";
    modum-font.url = "path:./flakes/modum-font";
    modum-font.inputs.nixpkgs.follows = "nixpkgs";
    miku-cursor.url = "path:./flakes/miku-cursor";
    miku-cursor.inputs.nixpkgs.follows = "nixpkgs";
    run-game.url = "git+file:///home/me/git/rhizone/run-game";
    run-game.flake = false;
    composer.url = "git+file:///home/me/git/rhizone/composer";
    composer.inputs.nixpkgs.follows = "nixpkgs";
    stardust-telescope.url = "github:StardustXR/telescope";
    stardust-telescope.inputs.nixpkgs.follows = "nixpkgs";
    vesktop-pkg-source.url = "github:NixOS/nixpkgs/73d14d1336eb90b63c5876ac05de6b7dffd0bb91";
    gemini-pkg-source.url = "github:ljxfstorm/nixpkgs/d193ce311bd02bd9676784594691d1c2c4ce7fbd";
    # NOTE: deliberately not `follows`-ing nixpkgs: hermes-agent pins its own
    # nixpkgs for the python/node dependency set, and overriding it breaks the
    # build.
    hermes-agent.url = "github:NousResearch/hermes-agent";
  };
  outputs =
    {
      self,
      nixpkgs,
      impermanence,
      ...
    }@inputs:
    {
      nixosConfigurations.pc = nixpkgs.lib.nixosSystem {
        specialArgs = {
          inherit inputs;
          my-config = import ./my-config.nix;
        };
        modules = [
          inputs.nixowos.nixosModules.default
          impermanence.nixosModules.impermanence
          ./configuration.nix
          inputs.composer.nixosModules.default
          {
            services.holes.enable = true;
            environment.persistence."/persistent".directories = [
              {
                directory = "/var/lib/holes";
                user = "holes";
                group = "holes";
              }
            ];
          }
        ];
      };
    };
}
