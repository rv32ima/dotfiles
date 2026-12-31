{
  pkgs,
  ...
}:
{
  # t4t.net SSH host CA public keys (mirrors t4t-net/infra certificates/ssh-host-ca*.pub;
  # dual-trust P-256 + P-384 during the PQC CA transition)
  home.file.".ssh/t4t-ca".text = ''
    @cert-authority * ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBGMZdIhB/gSYre5T3IOx82+PLl9yhOEV4/fZI0pOE23UEmSB0XCr90t3BQp/LkDWw7pPweaR1dAPqjV+sQ+Lxxs=
    @cert-authority * ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBPCT44C97el9I8q3ZN/R2XZ6girjpj7cPYGmEOJHkUOxfxcJNVh59H06CoHbSPOKtOIj5sXiHukE8tenm7eeYbUeWJ0huWy9w34tJTAfVvGtSehrzvzNSDtDPPSgVWfi2A==
  '';

  programs.git = {
    enable = true;
    settings = {
      user = {
        name = "kitty";
        email = "kitty@catmod.ing";
      };
      # t4t-net uses the step ssh cert via the normal agent,, personal repos
      # go thru the github-personal alias in ~/.dotfiles/ssh which uses 1p
      url."git@github-personal:rv32ima/".insteadOf = "git@github.com:rv32ima/";
    };
  };

  programs.jujutsu = {
    settings = {
      user = {
        name = "kitty";
        email = "15710074+rv32ima@users.noreply.github.com";
      };
    };
  };

  home.username = "ellie";
  home.packages = with pkgs; [
    age
    sops
    typst
    tinymist
    kubectx
    step-cli
    awscli2
    fluxcd
    doctl
  ];
}
