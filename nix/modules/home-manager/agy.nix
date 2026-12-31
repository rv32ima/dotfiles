{
  config,
  lib,
  pkgs,
  ...
}:
let
  lunaVmEnabled = config.rv32ima.lunaVm.enable or false;
  lunaVm = config.rv32ima.lunaVm.package or pkgs.rv32ima.luna-vm;
  icmEnabled = config.rv32ima.icm.enable or false;
  rexInboxEnabled = config.rv32ima.rexInbox.enable or false;

  voiceHooks = pkgs.rv32ima.luna-voice-hooks;
  icmBin = lib.getExe pkgs.rv32ima.icm;
  rexInbox = pkgs.rv32ima.rex-inbox;

  agyVoiceHook = {
    PreInvocation = [
      {
        type = "command";
        command = "${voiceHooks}/bin/luna-voice-agy";
        timeout = 10;
      }
    ];
  };

  icmAgyEntry = {
    command = icmBin;
    args = [ "serve" ];
    disabled = false;
  };
in
{
  home.packages = [
    # google's antigravity tui agent (binary is `agy`),, only in unstable so far
    pkgs.unstable.antigravity-cli
  ]
  ++ lib.optionals lunaVmEnabled [
    (pkgs.writeShellScriptBin "agy-vm" ''exec ${lunaVm}/bin/luna-vm --agy --dangerously-skip-permissions "$@"'')
  ];

  # agy custom agents (system-prompt level, avoids GEMINI.md's 24 KB rule cap)
  home.file.".gemini/config/agents".source =
    config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.dotfiles/agents";

  # _EXEBOX (agy's terminal sandbox) bind-mounts /usr nd /nix/store, not /run/current-system/sw/bin
  # or ~/.nix-profile/bin, so default it off on nixos while leaving ellie's other settings alone
  home.activation.agyNixOsSettings = lib.mkIf pkgs.stdenv.hostPlatform.isLinux (
    lib.hm.dag.entryAfter [ "linkGeneration" ] ''
      settings="${config.home.homeDirectory}/.gemini/antigravity-cli/settings.json"
      run mkdir -p "$(dirname "$settings")"
      current=$([ -s "$settings" ] && cat "$settings" || echo '{}')
      merged=$(${pkgs.jq}/bin/jq 'if has("enableTerminalSandbox") then . else .enableTerminalSandbox = false end' <<<"$current")
      run ${pkgs.bash}/bin/bash -c 'printf "%s\n" "$1" > "$2"' _ "$merged" "$settings"
    ''
  );

  # ~/.gemini/config/hooks.json also holds herdr's hook, so merge only our named "luna-voice" entry
  home.activation.agyVoiceHooks = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
    agy_hooks="${config.home.homeDirectory}/.gemini/config/hooks.json"
    run mkdir -p "$(dirname "$agy_hooks")"
    current=$(cat "$agy_hooks" 2>/dev/null || echo '{}')
    [[ -s "$agy_hooks" ]] || current='{}'
    merged=$(${pkgs.jq}/bin/jq --argjson hook ${lib.escapeShellArg (builtins.toJSON agyVoiceHook)} \
      '. + { "luna-voice": $hook }' <<<"$current")
    run ${pkgs.bash}/bin/bash -c 'printf "%s\n" "$1" > "$2"' _ "$merged" "$agy_hooks"
  '';

  home.activation.agyRexInboxSkill = lib.mkIf rexInboxEnabled (
    lib.hm.dag.entryAfter [ "linkGeneration" ] ''
      agy_skill="${config.home.homeDirectory}/.gemini/config/skills/rex-inbox/SKILL.md"
      run mkdir -p "$(dirname "$agy_skill")"
      run cp -f ${lib.escapeShellArg "${rexInbox}/share/rex-inbox/SKILL.md"} "$agy_skill"
    ''
  );

  # ~/.gemini/config/mcp_config.json is mutable runtime state, so merge th icm mcp entry on switch
  home.activation.agyIcmMcp = lib.mkIf icmEnabled (
    lib.hm.dag.entryAfter [ "linkGeneration" ] ''
      agy_json="${config.home.homeDirectory}/.gemini/config/mcp_config.json"
      run mkdir -p "$(dirname "$agy_json")"
      agy_current=$(cat "$agy_json" 2>/dev/null || echo '{}')
      [[ -s "$agy_json" ]] || agy_current='{}'
      agy_merged=$(${pkgs.jq}/bin/jq --argjson icm ${lib.escapeShellArg (builtins.toJSON icmAgyEntry)} \
        '.mcpServers = ((.mcpServers // {}) + { icm: $icm })' <<<"$agy_current")
      run ${pkgs.bash}/bin/bash -c 'printf "%s\n" "$1" > "$2"' _ "$agy_merged" "$agy_json"
    ''
  );
}
