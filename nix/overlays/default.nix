{ inputs, ... }:
final: prev:
let
  inherit (prev.stdenv.hostPlatform) system;
  # patch ziggit in-tree 2 accept git 2.48+'s extensions.relativeWorktrees until upstream supports it.
  # --system forces zig 2 load every dep from our patched dir instead of re-fetching on hash mismatch
  fix = inputs.fix.packages.${system}.default.overrideAttrs (_: {
    postConfigure = ''
      sysdeps="$NIX_BUILD_TOP/zig-system"
      mkdir -p "$sysdeps"
      patched=0
      for f in "$zigDeps"/*; do
        base=$(basename "$f")
        if [[ "$base" == *.tar.gz ]]; then
          name="''${base%.tar.gz}"
          mkdir -p "$sysdeps/$name"
          tar -xzf "$f" --strip-components=1 -C "$sysdeps/$name"
        else
          name="$base"
          cp -r --no-preserve=mode "$f" "$sysdeps/$name"
        fi
        if [[ "$name" == ziggit-* ]]; then
          substituteInPlace "$sysdeps/$name/lib/ziggit-repo/Repository.zig" \
            --replace-fail 'const known_extensions = [_][]const u8{"objectformat"};' \
                           'const known_extensions = [_][]const u8{ "objectformat", "relativeworktrees" };'
          patched=1
        fi
      done
      test "$patched" -eq 1
      zigBuildFlagsArray+=(--system "$sysdeps")
    '';
  });
  packagesDir = prev.lib.makeScope (extra: prev.newScope ({ inherit inputs fix; } // extra)) (
    self:
    (prev.lib.packagesFromDirectoryRecursive {
      inherit (self) callPackage;
      directory = ../packages;
    })
  );
  filteredPackages = prev.lib.filterAttrs (
    n: _: if system != "aarch64-darwin" && builtins.elem n [ "luna-vm" "rex-inbox-app" ] then false else true
  ) packagesDir;
in
{
  # merge into prev.rv32ima so consumer flakes (like t4t-net/infra) can layer their own packages on top
  rv32ima = (prev.rv32ima or { }) // filteredPackages;

  # one shared nixpkgs-unstable instance per pkgs (reuse consumer's if already provided)
  unstable =
    prev.unstable or (import inputs.nixpkgs-unstable {
      inherit system;
      config.allowUnfree = true;
    });

  inherit fix;
  zig = inputs.zig2nix.packages.${system}.zig-0_16_0;
  zls = inputs.zls.packages.${system}.default;
}
