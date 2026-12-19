{
  description = "Sandboxes for AI agents on NixOS";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    # For the test system of the checks alone
    home-manager = {
      url = "github:nix-community/home-manager/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixpak = {
      url = "github:nixpak/nixpak";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Not on this nixpkgs: it is built and tested against its own nixpkgs-unstable alone, and breaks on a stable release
    llm-agents.url = "github:numtide/llm-agents.nix";
    # On this nixpkgs: its own pin brings an older Electron and a second copy of everything the sandbox shares with
    # Claude Desktop
    paseo = {
      url = "github:getpaseo/paseo/v0.19.2";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    einat = {
      url = "github:EHfive/einat-ebpf";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    { self, nixpkgs, ... }@inputs:
    let
      forAllSystems = nixpkgs.lib.genAttrs [
        "x86_64-linux"
        "aarch64-linux"
      ];
      checksFor =
        system:
        import ./nix/checks {
          inherit self inputs;
          pkgs = nixpkgs.legacyPackages.${system};
        };
    in
    {
      # Keyed: a configuration may import them twice, directly and through the module of another flake
      homeModules.claude-desktop = {
        key = "agent-sandbox#homeModules.claude-desktop";
        imports = [ (import ./nix/home/claude-desktop { inherit inputs; }) ];
      };
      homeModules.paseo = {
        key = "agent-sandbox#homeModules.paseo";
        imports = [ (import ./nix/home/paseo { inherit inputs; }) ];
      };
      nixosModules.agent-sandbox = {
        key = "agent-sandbox#nixosModules.agent-sandbox";
        imports = [ (import ./nix/nixos/sandbox.nix { inherit self; }) ];
      };
      packages = forAllSystems (system: {
        netns-netkit = nixpkgs.legacyPackages.${system}.callPackage ./nix/packages/netns-netkit { };
        sandbox-hooks = nixpkgs.legacyPackages.${system}.callPackage ./nix/packages/sandbox-hooks { };
        subid-broker = nixpkgs.legacyPackages.${system}.callPackage ./nix/packages/subid-broker { };
        dbus-proxy = nixpkgs.legacyPackages.${system}.callPackage ./nix/packages/dbus-proxy { };
        permissions-broker = nixpkgs.legacyPackages.${system}.callPackage ./nix/packages/permissions-broker { };
        permissions-window = nixpkgs.legacyPackages.${system}.callPackage ./nix/packages/permissions-window { };
        request-send = nixpkgs.legacyPackages.${system}.callPackage ./nix/packages/request-send { };
        app-log = nixpkgs.legacyPackages.${system}.callPackage ./nix/packages/app-log { };
        launcher = nixpkgs.legacyPackages.${system}.callPackage ./nix/packages/launcher { };
        sandbox-uplink = nixpkgs.legacyPackages.${system}.callPackage ./nix/packages/sandbox-uplink { };
        einat = nixpkgs.legacyPackages.${system}.callPackage ./nix/packages/einat { input = inputs.einat; };
        paseo-desktop = nixpkgs.legacyPackages.${system}.callPackage ./nix/packages/paseo { input = inputs.paseo; };
      });
      checks = forAllSystems (system: (checksFor system).checks);
      tests = forAllSystems (system: (checksFor system).tests);
      # Built by CI, outside nix flake check
      legacyPackages = forAllSystems (system: { vm-loop-full = (checksFor system).vmLoopFull; });
    };
}
