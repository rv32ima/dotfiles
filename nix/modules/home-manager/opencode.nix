{
  pkgs,
  config,
  lib,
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

  icmOpencodeEntry = {
    type = "local";
    protocol = "legacy";
    command = [
      icmBin
      "serve"
    ];
  };

  halogenProviderEntry = {
    name = "Halogen";
    package = "@ai-sdk/openai-compatible";
    settings = {
      baseURL = "https://llm.tail09d5b.ts.net/v1";
      apiKey = "{file:~/.config/halogen/api-key}";
    };
    models."qwen3.8-flash-next" = {
      name = "Qwen 3.8 Flash Next (Halogen)";
      limit = {
        context = 262144;
        output = 16384;
      };
      capabilities = {
        tools = true;
        input = [
          "text"
          "image"
        ];
        output = [ "text" ];
        reasoning.supported = true;
      };
    };
  };
in
{
  home.packages = [
    pkgs.rv32ima.opencode
  ]
  ++ lib.optionals lunaVmEnabled [
    # in here th vm is th execution boundary, so auto-approve permissions inside luna-sandbox
    (pkgs.writeShellScriptBin "opencode-vm" ''exec ${lunaVm}/bin/luna-vm --opencode --auto "$@"'')
  ];

  home.file = {
    ".config/opencode/AGENTS.md".source =
      config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.dotfiles/claude/CLAUDE.md";

    ".config/opencode/plugins/luna-voice.js".source =
      "${voiceHooks}/share/luna-voice-hooks/opencode-plugin.js";
  };

  home.activation.opencodeRexInboxSkill = lib.mkIf rexInboxEnabled (
    lib.hm.dag.entryAfter [ "linkGeneration" ] ''
      oc_skill="${config.home.homeDirectory}/.config/opencode/skills/rex-inbox/SKILL.md"
      run mkdir -p "$(dirname "$oc_skill")"
      run cp -f ${lib.escapeShellArg "${rexInbox}/share/rex-inbox/SKILL.md"} "$oc_skill"
    ''
  );

  # ~/.config/opencode/opencode.json is mutable runtime state, so merge th icm mcp entry on switch
  home.activation.opencodeIcmMcp = lib.mkIf icmEnabled (
    lib.hm.dag.entryAfter [ "linkGeneration" ] ''
      oc_json="${config.home.homeDirectory}/.config/opencode/opencode.json"
      run mkdir -p "$(dirname "$oc_json")"
      current=$(cat "$oc_json" 2>/dev/null || echo '{}')
      [[ -s "$oc_json" ]] || current='{}'
      merged=$(${pkgs.jq}/bin/jq --argjson icm ${lib.escapeShellArg (builtins.toJSON icmOpencodeEntry)} \
        '.mcp = ((.mcp // {}) | .servers = ((.servers // {}) + { icm: $icm }))' <<<"$current")
      run ${pkgs.bash}/bin/bash -c 'printf "%s\n" "$1" > "$2"' _ "$merged" "$oc_json"
    ''
  );

  # personal halogen llm (svc:llm on experimental-skin); gated on lunaVmEnabled like claude-halogen
  home.activation.opencodeHalogenProvider = lib.mkIf lunaVmEnabled (
    lib.hm.dag.entryAfter [ "linkGeneration" "opencodeIcmMcp" ] ''
      oc_json="${config.home.homeDirectory}/.config/opencode/opencode.json"
      run mkdir -p "$(dirname "$oc_json")"
      current=$(cat "$oc_json" 2>/dev/null || echo '{}')
      [[ -s "$oc_json" ]] || current='{}'
      merged=$(${pkgs.jq}/bin/jq --argjson halogen ${lib.escapeShellArg (builtins.toJSON halogenProviderEntry)} \
        '.providers = ((.providers // {}) + { halogen: $halogen })' <<<"$current")
      run ${pkgs.bash}/bin/bash -c 'printf "%s\n" "$1" > "$2"' _ "$merged" "$oc_json"
    ''
  );
}
