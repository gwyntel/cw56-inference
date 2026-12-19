{
  description = "CW56-58 inference box: NixOS auto-install USB (llama.cpp Vulkan + BlyncLight status)";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

  outputs = { self, nixpkgs }: {
    nixosConfigurations.inference = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [ ./inference/configuration.nix ./inference/timemachine.nix ];
    };

    nixosConfigurations.installer = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        "${nixpkgs}/nixos/modules/installer/cd-dvd/installation-cd-minimal.nix"
        ./installer/configuration.nix
      ];
      specialArgs.inference = self.nixosConfigurations.inference;
    };
  };
}
