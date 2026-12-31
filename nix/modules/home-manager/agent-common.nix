{
  pkgs,
  config,
  lib,
  ...
}:
let
  lunaVmCfg = config.rv32ima.lunaVm;
  icmCfg = config.rv32ima.icm;

  icmConfigPath =
    if pkgs.stdenv.hostPlatform.isDarwin then
      "Library/Application Support/dev.icm.icm/config.toml"
    else
      ".config/icm/config.toml";
  icmConfig = (pkgs.formats.toml { }).generate "icm-config.toml" {
    embeddings.enabled = true;
    extraction.summarizer.provider = "auto";
  };
in
{
  options.rv32ima = {
    lunaVm = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Install luna-vm, its *-vm harness wrappers, luna-gh, and claude-halogen.";
      };

      opRef = lib.mkOption {
        type = lib.types.str;
        default = "op://Employee/luna-sandbox-sa/credential";
        description = "1Password secret reference for OP_SERVICE_ACCOUNT_TOKEN inside luna-sandbox (empty to disable).";
      };

      package = lib.mkOption {
        type = lib.types.package;
        readOnly = true;
        default = pkgs.rv32ima.luna-vm.override {
          defaultOpRef = lunaVmCfg.opRef;
        };
        description = "Configured luna-vm package shared by individual harness *-vm wrappers.";
      };
    };

    icm.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Install icm memory MCP server and wire it into enabled harnesses.";
    };
  };

  config = {
    home.packages = [
      # agent-native terminal workspace manager (local + remote luna-sandbox over ssh)
      pkgs.rv32ima.herdr
    ]
    ++ lib.optionals icmCfg.enable [
      # shared local sqlite + onnx memory mcp server across harnesses
      pkgs.rv32ima.icm
    ]
    ++ lib.optionals lunaVmCfg.enable [
      # luna's own github identity (th luna-t4t app), so her PRs need ellie's approval
      pkgs.rv32ima.luna-gh
      lunaVmCfg.package
      (pkgs.writeShellScriptBin "herdr-vm" ''exec ${lunaVmCfg.package}/bin/luna-vm --herdr "$@"'')
    ];

    home.file = lib.optionalAttrs icmCfg.enable {
      ${icmConfigPath}.source = icmConfig;
    };
  };
}
