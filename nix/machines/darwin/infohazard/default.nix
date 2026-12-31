{
  lib,
  pkgs,
  self,
  ...
}:
{
  imports = [
    self.darwinModules.workstation
    self.darwinModules.linux-builder
    self.darwinModules.user-ellie
  ];

  config = {
    rv32ima.machine.workstation.enable = true;

    # Tailscale Split DNS doesn't work with the OSS-built
    # client, like what comes from Nix. Alas, we have to use the "real" version that
    # uses a kernel extension.
    services.tailscale.enable = lib.mkForce false;
    services.tailscale.package = pkgs.unstable.tailscale;
    homebrew = {
      casks = [
        "tailscale-app"
      ];
    };

    nix.linux-builder = {
      enable = true;
      ephemeral = true;
      maxJobs = 10;
    };

    nix.distributedBuilds = true;
    nix.settings.max-jobs = 10;
    # scoped 2 infohazard only: github actions signs luna-sandbox-guest w this key,
    # never trusted by th colo/cloud fleet
    nix.settings.trusted-public-keys = [
      "cache.t4t.net-luna-sandbox-1:oq2Im28mKFI7uiMhHJQOlj7U25RJmHsKSVBSVdvoqHI="
      "cache.t4t.net-luna-sandbox-2:BirvlFeLExgVixfSISjQVqQ63rEfXTQgnI+b6NT9iLY="
    ];
    # microvm-store-disk.erofs + nixos-system-luna-sandbox set allowSubstitutes = false,
    # so override tht here so infohazard pulls th cached arm64 closure from cache.t4t.net
    nix.settings.always-allow-substitutes = true;
    nix.buildMachines = [
      {
        hostName = "nix-builder.tail09d5b.ts.net";
        system = "x86_64-linux";
        maxJobs = 12;
        speedFactor = 10;
        sshUser = "nix";
        sshKey = "/etc/nix/builder_ed25519";
        protocol = "ssh";
        supportedFeatures = [
          "benchmark"
          "big-parallel"
          "nixos-test"
        ];
        mandatoryFeatures = [ ];
      }
    ];

    system.stateVersion = 6;
    home-manager.sharedModules = [ { home.stateVersion = "26.05"; } ];
    system.primaryUser = "ellie";
    nixpkgs.hostPlatform = "aarch64-darwin";
    networking.domain = "net.ellie.fm";
  };
}
