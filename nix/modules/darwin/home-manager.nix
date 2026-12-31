{
  inputs,
  ...
}:
{
  imports = [
    inputs.home-manager.darwinModules.home-manager
  ];

  config = {
    home-manager.useGlobalPkgs = true;
    home-manager.useUserPackages = true;
    home-manager.extraSpecialArgs = {
      inherit inputs;
    };

    # nix.gc / nix-collect-garbage only expire th nix-darwin system profile; home-manager gens
    # under ~/.local/state/nix/profiles/home-manager-*-link stay gc roots forever unless something
    # expires em >,< (148gb of old gens piled up on infohazard once). keep just th current one
    # nightly at 3:05, before nix.gc runs at 3:15 so tht night's collect frees th store paths.
    home-manager.sharedModules = [
      (
        { config, pkgs, ... }:
        {
          launchd.agents.hm-expire-generations = {
            enable = true;
            config = {
              ProgramArguments = [
                "${pkgs.bash}/bin/bash"
                "-c"
                ''
                  set -euo pipefail
                  profiles="${config.xdg.stateHome}/nix/profiles"
                  [ -e "$profiles/home-manager" ] || exit 0
                  cur="$(readlink "$profiles/home-manager")"
                  for l in "$profiles"/home-manager-*-link; do
                    [ -e "$l" ] || continue
                    [ "$(basename "$l")" = "$cur" ] || rm -v -- "$l"
                  done
                ''
              ];
              StartCalendarInterval = [
                {
                  Hour = 3;
                  Minute = 5;
                }
              ];
              StandardOutPath = "${config.home.homeDirectory}/Library/Logs/hm-expire-generations.log";
              StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/hm-expire-generations.err.log";
            };
          };
        }
      )
    ];
  };
}
