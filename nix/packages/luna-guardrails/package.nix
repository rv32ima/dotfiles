{
  lib,
  stdenvNoCC,
  nodejs,
}:
# jev permission guardrail 4 opencode V2: reviews pending `ask` prompts with a
# cheap System One decision model nd only auto-allows when every risk predicate
# is confidently clear. fails closed on anything weird.
# wired up in nix/modules/home-manager/opencode.nix nd nix/machines/microvm/luna-sandbox.nix
stdenvNoCC.mkDerivation {
  pname = "luna-guardrails";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./opencode_plugin.js
      ./opencode_tui_plugin.js
      ./test.mjs
      ./package.json
    ];
  };

  nativeCheckInputs = [ nodejs ];
  doCheck = true;
  checkPhase = ''
    runHook preCheck
    node --check opencode_tui_plugin.js
    node --test test.mjs
    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall
    install -Dm644 opencode_plugin.js "$out/share/luna-guardrails/opencode-plugin.js"
    install -Dm644 opencode_tui_plugin.js "$out/share/luna-guardrails/opencode-tui-plugin.js"
    runHook postInstall
  '';

  meta = {
    description = "OpenCode V2 jev permission guardrail plugin (luna)";
    license = lib.licenses.mit;
  };
}
