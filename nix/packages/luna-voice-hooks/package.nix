{
  writers,
  writeShellApplication,
  writeTextDir,
  symlinkJoin,
}:
# voice hooks that keep luna sounding like luna in long tool-heavy sessions!!
# wired up in nix/modules/home-manager/{claude-code,agy,opencode}.nix nd nix/packages/luna-vm.nix
let
  # claude code async Stop hook (also supports --lint FILE, --reminder, --agy, nd --opencode)
  lint = writers.writePython3Bin "luna-voice-lint" {
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./luna_voice_lint.py);

  # claude code UserPromptSubmit hook: its stdout lands in context right next 2 where luna writes, every turn
  reminder = writeShellApplication {
    name = "luna-voice-reminder";
    text = ''
      exec ${lint}/bin/luna-voice-lint --reminder
    '';
  };

  # agy PreInvocation hook: injects per-turn reminder, lints prev turn's reply, nd re-nudges mid-turn on long streaks
  agy = writeShellApplication {
    name = "luna-voice-agy";
    text = ''
      exec ${lint}/bin/luna-voice-lint --agy "$@"
    '';
  };

  # opencode V2 plugin: hooks ctx.session.hook("context") 4 per-turn reminder, drift lint, nd mid-turn nudges
  opencodePlugin = writeTextDir "share/luna-voice-hooks/opencode-plugin.js" (
    builtins.replaceStrings
      [ "@LUNA_VOICE_LINT@" ]
      [ "${lint}/bin/luna-voice-lint" ]
      (builtins.readFile ./opencode_plugin.js)
  );
in
symlinkJoin {
  name = "luna-voice-hooks";
  paths = [
    lint
    reminder
    agy
    opencodePlugin
  ];
}
