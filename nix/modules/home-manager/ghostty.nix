{
  config,
  pkgs,
  lib,
  ...
}:
{
  programs.ghostty = {
    enable = true;
    # on darwin ghostty comes from th cask (modules/darwin/workstation.nix), not th store;
    # shell integration still works, it just reads $GHOSTTY_RESOURCES_DIR from th app
    package = lib.mkIf pkgs.stdenv.isDarwin null;
  };

  home.file.".config/ghostty" = {
    source = config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.dotfiles/ghostty";
    recursive = true;
  };
}
