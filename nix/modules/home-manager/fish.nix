{ config, ... }:
{
  programs.fish = {
    enable = true;
    shellInit = ''
      cat ${config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.dotfiles/fish/init.fish"} | source
    '';
  };
}
