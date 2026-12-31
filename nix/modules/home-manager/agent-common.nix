{
  pkgs,
  config,
  lib,
  ...
}:
let
  lunaVmCfg = config.rv32ima.lunaVm;
  icmCfg = config.rv32ima.icm;
  rexInboxCfg = config.rv32ima.rexInbox;

  rexInbox = pkgs.rv32ima.rex-inbox;
  rexInboxBin = lib.getExe rexInbox;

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

    rexInbox.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Install rex-inbox hub/CLI and wire its skills and hooks into enabled harnesses.";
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
    ++ lib.optionals rexInboxCfg.enable [
      # inter-agent messaging hub & inbox on top of Rex
      rexInbox
    ]
    ++ lib.optionals lunaVmCfg.enable [
      # luna's own github identity (th luna-t4t app), so her PRs need ellie's approval
      pkgs.rv32ima.luna-gh
      lunaVmCfg.package
      (pkgs.writeShellScriptBin "herdr-vm" ''exec ${lunaVmCfg.package}/bin/luna-vm --herdr "$@"'')
    ];

    home.file =
      lib.optionalAttrs icmCfg.enable {
        ${icmConfigPath}.source = icmConfig;
      }
      // lib.optionalAttrs rexInboxCfg.enable {
        # stable path 4 Rex init.lua: dofile(os.getenv("HOME") .. "/.config/rex/rex-inbox.lua")
        ".config/rex/rex-inbox.lua".source = "${rexInbox}/share/rex-inbox/init.lua";
      };

    # install rex-inbox skill nd Stop hooks (claude Stop hook is merged by claude-code.nix beforehand)
    home.activation.rexInboxSetup = lib.mkIf rexInboxCfg.enable (
      lib.hm.dag.entryAfter [ "linkGeneration" ] ''
        run ${rexInboxBin} skill install >/dev/null 2>&1 || true
        run ${rexInboxBin} hooks install >/dev/null 2>&1 || true
      ''
    );
  };
}
