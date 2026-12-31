{
  lib,
  config,
  pkgs,
  self,
  ...
}:
{
  options = {
    rv32ima.machine.workstation.enable = lib.mkEnableOption "is this a workstation";
  };

  imports = [
    ./aerospace.nix
    ./ssh-askpass-gui.nix
  ];

  config = {
    # disk keeps filling up >_< prune old generations daily (launchd catches up on wake if th
    # laptop was asleep at 3am), dedupe th store weekly, nd gc mid-build if it gets tight anyway.
    # NOTE: this only expires th nix-darwin system profile; home-manager generations get their own
    # nightly launchd agent in modules/darwin/home-manager.nix.
    nix.gc = {
      automatic = true;
      interval = {
        Hour = 3;
        Minute = 15;
      };
      options = "--delete-older-than 7d";
    };
    nix.optimise.automatic = true;
    nix.settings.min-free = 5 * 1024 * 1024 * 1024;
    nix.settings.max-free = 20 * 1024 * 1024 * 1024;

    environment.shells = [
      pkgs.fish
    ];

    environment.systemPackages = [
      pkgs.openssh
    ];

    programs.zsh.enable = true;
    programs.fish.enable = true;
    programs.fish.useBabelfish = true;

    # on darwin ghostty comes from th cask, not th store!! once macos launches an
    # .app it slaps com.apple.macl on th bundle nd then nix gc cant delete it
    # (not even as root) so every old ghostty-bin wud wedge th nightly gc >,<
    homebrew.casks = [ "ghostty" ];

    home-manager.users.${config.system.primaryUser} = {
      imports = [
        self.homeManagerModules.workstation
      ];
      rv32ima.services.ssh-agent.enable = true;
    };

    # launchd-started apps (Rex.app's ssh://) get apple's empty launchd agent, not fish's
    # SSH_AUTH_SOCK, so point ssh at our agent's fixed link. same rule as th shell init in
    # home-manager/ssh-agent.nix: hands off inside ai-sandbox, which brings its own agent.
    # cant test SSH_AUTH_SOCK itself here: ssh runs Match exec thru $SHELL -c nd fish/zsh init
    # re-export it b4 th test runs. /bin/sh cuz $SHELL may b fish
    programs.ssh.extraConfig = ''
      Match exec "/bin/sh -c 'test -z \"''${AI_SANDBOX_ACTIVE:-}\"'"
        IdentityAgent ~/.ssh/agent.sock
    '';

    services.tailscale.enable = true;

    system.defaults.dock.autohide = true;
    system.defaults.dock.mru-spaces = false;
    system.defaults.dock.show-recents = false;
    system.defaults.finder.AppleShowAllExtensions = true;
    system.defaults.finder.AppleShowAllFiles = true;

    system.defaults.NSGlobalDomain.NSAutomaticCapitalizationEnabled = false;
    system.defaults.NSGlobalDomain.NSAutomaticDashSubstitutionEnabled = false;
    system.defaults.NSGlobalDomain.NSAutomaticInlinePredictionEnabled = false;
    system.defaults.NSGlobalDomain.NSAutomaticPeriodSubstitutionEnabled = false;
    system.defaults.NSGlobalDomain.NSAutomaticQuoteSubstitutionEnabled = false;
    system.defaults.NSGlobalDomain.NSAutomaticSpellingCorrectionEnabled = false;
    system.defaults.NSGlobalDomain.NSDocumentSaveNewDocumentsToCloud = false;

    system.defaults.NSGlobalDomain."com.apple.keyboard.fnState" = true;
    system.defaults.WindowManager.AutoHide = true;
  };
}
