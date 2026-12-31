{
  pkgs,
  config,
  lib,
  ...
}:
let
  lunaVmEnabled = config.rv32ima.lunaVm.enable or false;
  lunaVm = config.rv32ima.lunaVm.package or pkgs.rv32ima.luna-vm;
in
{
  # host pi-coding-agent can live here too once wanted outside luna-sandbox
  home.packages = lib.optionals lunaVmEnabled [
    (pkgs.writeShellScriptBin "pi-vm" ''exec ${lunaVm}/bin/luna-vm --pi "$@"'')
  ];
}
