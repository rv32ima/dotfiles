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

  icmBin = lib.getExe pkgs.rv32ima.icm;
  pythonTomlkit = pkgs.python3.withPackages (ps: [ ps.tomlkit ]);
in
{
  home.packages = [
    # openai's codex cli,, ~/.dotfiles/bin/codex runs it thru ai-sandbox on th work laptop
    pkgs.unstable.codex
  ]
  ++ lib.optionals lunaVmEnabled [
    # in here th vm is th execution boundary
    (pkgs.writeShellScriptBin "codex-vm" ''exec ${lunaVm}/bin/luna-vm --codex -c approval_policy='"never"' -c sandbox_mode='"danger-full-access"' "$@"'')
  ];

  home.file.".codex/AGENTS.md".source =
    config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.dotfiles/claude/CLAUDE.md";

  # ~/.codex/config.toml is mutable runtime state, so merge th icm mcp entry on switch
  home.activation.codexIcmMcp = lib.mkIf icmEnabled (
    lib.hm.dag.entryAfter [ "linkGeneration" ] ''
      codex_toml="${config.home.homeDirectory}/.codex/config.toml"
      run mkdir -p "$(dirname "$codex_toml")"
      run ${pythonTomlkit}/bin/python3 - "$codex_toml" ${lib.escapeShellArg icmBin} <<'PY'
import os, sys, tomlkit

path, icm_bin = sys.argv[1], sys.argv[2]
doc = tomlkit.parse(open(path).read()) if os.path.exists(path) else tomlkit.document()
servers = doc.setdefault("mcp_servers", tomlkit.table(is_super_table=True))
entry = tomlkit.table()
entry["command"] = icm_bin
entry["args"] = ["serve"]
servers["icm"] = entry
with open(path, "w") as f:
    f.write(tomlkit.dumps(doc))
PY
    ''
  );
}
