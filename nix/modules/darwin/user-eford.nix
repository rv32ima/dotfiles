{
  pkgs,
  self,
  ...
}:
{
  users.users."eford" = {
    shell = pkgs.fish;
    home = "/Users/eford";
    createHome = true;
  };

  home-manager.users."eford".imports = [
    self.homeManagerModules.eford
  ];
}
