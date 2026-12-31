{
  description = "ellie's personal dotfiles, home-manager, darwin workstations, and luna-sandbox";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";
    nixpkgs-darwin.url = "github:NixOS/nixpkgs/nixpkgs-26.11";
    flake-utils.url = "github:numtide/flake-utils";
    flake-parts.url = "github:hercules-ci/flake-parts";
    nix-darwin = {
      url = "github:nix-darwin/nix-darwin/nix-darwin-26.11";
      inputs.nixpkgs.follows = "nixpkgs-darwin";
    };
    nix-homebrew = {
      url = "github:zhaofengli-wip/nix-homebrew";
    };
    homebrew-core = {
      url = "github:homebrew/homebrew-core";
      flake = false;
    };
    homebrew-cask = {
      url = "github:homebrew/homebrew-cask";
      flake = false;
    };
    homebrew-bundle = {
      url = "github:homebrew/homebrew-bundle";
      flake = false;
    };
    darwin-ssh-askpass = {
      url = "github:theseal/homebrew-ssh-askpass";
      flake = false;
    };
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    home-manager = {
      url = "github:nix-community/home-manager/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    zig2nix = {
      url = "github:rv32ima/zig2nix";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
      inputs.flake-utils.follows = "flake-utils";
    };
    zls = {
      url = "github:zigtools/zls/0.16.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    microvm = {
      url = "github:microvm-nix/microvm.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # prebuilt release binary patched against its own nixpkgs (pam runpath etc), so no follows
    rex.url = "https://pkgs.superlogical.com/rex/nix/preview.tar.gz";
    # self-contained npins flake (brings its own zig 0.17.1), no inputs 2 follow;
    # fork branch combining psyclyx/fix#87 (runCommand double-free + tar decompressors)
    # and our shutdown/speculation hang fix until both land upstream
    fix.url = "github:rv32ima/fix/rv32ima-infra";
  };

  outputs =
    inputs@{
      self,
      nixpkgs,
      flake-parts,
      nix-darwin,
      ...
    }:
    flake-parts.lib.mkFlake { inherit inputs; } (
      { inputs, ... }:
      {
        systems = [
          "x86_64-linux"
          "aarch64-linux"
          "aarch64-darwin"
        ];

        flake =
          let
            lib = nixpkgs.lib;
            darwinMachineFiles = builtins.attrNames (
              lib.filterAttrs (_: v: v == "directory") (builtins.readDir ./nix/machines/darwin)
            );
          in
          {
            darwinConfigurations = builtins.listToAttrs (
              map (hostName: {
                name = hostName;
                value = self.lib.darwinSystem' hostName ./nix/machines/darwin/${hostName}/default.nix;
              }) darwinMachineFiles
            );

            nixosConfigurations = {
              luna-sandbox = nixpkgs.lib.nixosSystem {
                system = "aarch64-linux";
                specialArgs = { inherit self inputs; };
                modules = [ ./nix/machines/microvm/luna-sandbox.nix ];
              };
            };

            lib = {
              darwinSystem' =
                machineName: machineModule:
                nix-darwin.lib.darwinSystem {
                  modules = [
                    { networking.hostName = machineName; }
                    self.darwinModules.base
                    machineModule
                  ];
                  specialArgs = {
                    inherit self inputs;
                    platform = "darwin";
                  };
                };
            };

            nixosModules = {
              shared-nix-config = ./nix/modules/shared/nix-config.nix;
              shared-nixpkgs = ./nix/modules/shared/nixpkgs.nix;
            };

            darwinModules = {
              base = ./nix/modules/darwin/base.nix;
              linux-builder = ./nix/modules/darwin/linux-builder.nix;
              nix-socket-proxy = ./nix/modules/darwin/nix-socket-proxy.nix;
              rex-socket-proxy = ./nix/modules/darwin/rex-socket-proxy.nix;
              user-eford = ./nix/modules/darwin/user-eford.nix;
              user-ellie = ./nix/modules/darwin/user-ellie.nix;
              workstation = ./nix/modules/darwin/workstation.nix;
            };

            homeManagerModules = {
              agent-common = ./nix/modules/home-manager/agent-common.nix;
              agy = ./nix/modules/home-manager/agy.nix;
              claude-code = ./nix/modules/home-manager/claude-code.nix;
              codex = ./nix/modules/home-manager/codex.nix;
              common = import ./nix/modules/home-manager/common.nix {
                fixModule = inputs.fix.homeManagerModules.fix;
              };
              eford = ./nix/modules/home-manager/eford.nix;
              ellie = ./nix/modules/home-manager/ellie.nix;
              fish = ./nix/modules/home-manager/fish.nix;
              gh = ./nix/modules/home-manager/gh.nix;
              ghostty = ./nix/modules/home-manager/ghostty.nix;
              jjui = ./nix/modules/home-manager/jjui.nix;
              jujutsu = ./nix/modules/home-manager/jujutsu.nix;
              neovim = ./nix/modules/home-manager/neovim.nix;
              opencode = ./nix/modules/home-manager/opencode.nix;
              pi = ./nix/modules/home-manager/pi.nix;
              rex = ./nix/modules/home-manager/rex.nix;
              ssh-agent = ./nix/modules/home-manager/ssh-agent.nix;

              server = {
                imports = [
                  self.homeManagerModules.common
                  self.homeManagerModules.fish
                  self.homeManagerModules.neovim
                  self.homeManagerModules.jujutsu
                ];
              };

              workstation = {
                imports = [
                  self.homeManagerModules.common
                  self.homeManagerModules.fish
                  self.homeManagerModules.ghostty
                  self.homeManagerModules.gh
                  self.homeManagerModules.neovim
                  self.homeManagerModules.jujutsu
                  self.homeManagerModules.agent-common
                  self.homeManagerModules.agy
                  self.homeManagerModules.claude-code
                  self.homeManagerModules.codex
                  self.homeManagerModules.opencode
                  self.homeManagerModules.pi
                  self.homeManagerModules.jjui
                  self.homeManagerModules.rex
                  self.homeManagerModules.ssh-agent
                ];
              };
            };

            overlays = {
              default = import ./nix/overlays/default.nix { inherit inputs; };
            };
          };

        perSystem =
          {
            system,
            ...
          }:
          let
            pkgs = import inputs.nixpkgs {
              inherit system;
              overlays = builtins.attrValues inputs.self.overlays;
            };
          in
          {
            legacyPackages = {
              inherit (pkgs) rv32ima;
            };

            packages =
              pkgs.lib.optionalAttrs (system == "aarch64-darwin") {
                inherit (pkgs.rv32ima) luna-vm;
              }
              // pkgs.lib.optionalAttrs (system == "aarch64-linux") {
                # every aarch64-linux drv microvm.runner.vfkit references, so CI can build + cache
                # luna-sandbox on native arm64 without needing a darwin host 4 th vfkit wrapper
                luna-sandbox-guest =
                  let
                    cfg = self.nixosConfigurations.luna-sandbox.config;
                    guestPkgs = self.nixosConfigurations.luna-sandbox.pkgs;
                  in
                  pkgs.linkFarm "luna-sandbox-guest" {
                    kernel = cfg.system.build.kernel;
                    initrd = cfg.system.build.initialRamdisk;
                    toplevel = cfg.system.build.toplevel;
                    closure-info = guestPkgs.closureInfo { rootPaths = [ cfg.system.build.toplevel ]; };
                    store-disk = cfg.microvm.storeDisk;
                  };
              };
          };
      }
    );
}
