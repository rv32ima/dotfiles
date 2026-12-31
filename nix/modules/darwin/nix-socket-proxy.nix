# nix-socket-proxy: bypass ai-sandbox restrictions without ssh/sshd!!
# authenticates localhost tcp connections with a per-launch 256-bit token (0600 env/token
# inside a 0700 dir) before bridging to /nix/var/nix/daemon-socket/socket

{
  config,
  pkgs,
  ...
}:

let
  user = config.system.primaryUser;
  home = config.users.users.${user}.home;
  proxyDir = "/tmp/ds-nix-proxy-${user}";
  proxyPort = 3939;
  pluginPath = "${pkgs.rv32ima.lix-tcp-store}/lib/liblix-tcp-store${pkgs.stdenv.hostPlatform.extensions.sharedLibrary}";
  startScript = pkgs.writeShellScript "start-nix-socket-proxy" ''
    set -euo pipefail
    umask 077

    PROXY_DIR="${proxyDir}"
    TOKEN_FILE="$PROXY_DIR/token"
    ENV_FILE="$PROXY_DIR/env"

    # /tmp is world-writable; refuse symlinks or a dir owned by anyone else
    if [ -L "$PROXY_DIR" ]; then
      echo "refusing symlinked proxy dir: $PROXY_DIR" >&2
      exit 1
    fi
    if [ ! -e "$PROXY_DIR" ]; then
      mkdir -m 700 "$PROXY_DIR"
    fi
    if [ -L "$PROXY_DIR" ] || [ ! -d "$PROXY_DIR" ]; then
      echo "proxy dir is not a real directory: $PROXY_DIR" >&2
      exit 1
    fi
    if [ "$(stat -f '%u' "$PROXY_DIR")" != "$(id -u)" ]; then
      echo "proxy dir not owned by current user: $PROXY_DIR" >&2
      exit 1
    fi
    chmod 700 "$PROXY_DIR"

    TOKEN=$(${pkgs.openssl}/bin/openssl rand -hex 32)

    TOKEN_TMP=$(mktemp "$PROXY_DIR/token.XXXXXX")
    ENV_TMP=$(mktemp "$PROXY_DIR/env.XXXXXX")
    trap 'rm -f "$TOKEN_TMP" "$ENV_TMP"' EXIT

    printf '%s\n' "$TOKEN" > "$TOKEN_TMP"
    chmod 600 "$TOKEN_TMP"
    mv -f "$TOKEN_TMP" "$TOKEN_FILE"

    {
      printf "export NIX_TCP_TOKEN='%s'\n" "$TOKEN"
      cat <<'EOF'
    export NIX_REMOTE='tcp://127.0.0.1:${toString proxyPort}'
    export NIX_CONFIG="plugin-files = ${pluginPath}''${NIX_CONFIG:+
    $NIX_CONFIG}"
    EOF
    } > "$ENV_TMP"
    chmod 600 "$ENV_TMP"
    mv -f "$ENV_TMP" "$ENV_FILE"
    trap - EXIT

    echo "proxying 127.0.0.1:${toString proxyPort} -> /nix/var/nix/daemon-socket/socket (token auth enabled)"
    echo "  env: source $ENV_FILE"

    exec ${pkgs.rv32ima.lix-tcp-store}/bin/nix-socket-proxy \
      "${toString proxyPort}" \
      "/nix/var/nix/daemon-socket/socket" \
      "$TOKEN_FILE"
  '';
in
{
  launchd.user.agents.nix-socket-proxy = {
    serviceConfig = {
      ProgramArguments = [ "${startScript}" ];
      RunAtLoad = true;
      KeepAlive = true;
      StandardOutPath = "${home}/Library/Logs/nix-socket-proxy.log";
      StandardErrorPath = "${home}/Library/Logs/nix-socket-proxy.log";
    };
  };
}
