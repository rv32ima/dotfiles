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

  voiceHooks = pkgs.rv32ima.luna-voice-hooks;
  guardrails = pkgs.rv32ima.luna-guardrails;
  icmBin = lib.getExe pkgs.rv32ima.icm;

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
    # no --auto: jev guardrails auto-allow confident-safe asks, risky/uncertain ones still reach ellie
    (pkgs.writeShellScriptBin "opencode-vm" ''exec ${lunaVm}/bin/luna-vm --opencode "$@"'')
  ];

  home.file = {
    ".config/opencode/AGENTS.md".source =
      config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.dotfiles/claude/CLAUDE.md";

    ".config/opencode/plugins/luna-voice.js".source =
      "${voiceHooks}/share/luna-voice-hooks/opencode-plugin.js";

    ".config/opencode/plugins/luna-guardrails.js".source =
      "${guardrails}/share/luna-guardrails/opencode-plugin.js";

    ".config/opencode/luna-guardrails-tui/tui.js".source =
      "${guardrails}/share/luna-guardrails/opencode-tui-plugin.js";
  };

  # cli.json is mutable (herdr writes it), so merge th guardrails TUI toast plugin on switch
  home.activation.opencodeGuardrailsTui = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
    cli_json="${config.home.homeDirectory}/.config/opencode/cli.json"
    run mkdir -p "$(dirname "$cli_json")"
    current=$(cat "$cli_json" 2>/dev/null || echo '{}')
    [[ -s "$cli_json" ]] || current='{}'
    merged=$(${pkgs.jq}/bin/jq '.plugins = ((.plugins // []) | if index("./luna-guardrails-tui") then . else . + ["./luna-guardrails-tui"] end)' <<<"$current")
    run ${pkgs.bash}/bin/bash -c 'printf "%s\n" "$1" > "$2"' _ "$merged" "$cli_json"
  '';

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
