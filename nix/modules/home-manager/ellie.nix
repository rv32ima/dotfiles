{
  pkgs,
  ...
}:
{
  # t4t.net SSH host CA public key (ECDSA P-384, mirrors t4t-net/infra certificates/ssh-host-ca-p384.pub)
  home.file.".ssh/t4t-ca".text = ''
    @cert-authority *.t4t.net,*.tail09d5b.ts.net,canary,cert-authority,experimental-skin,ghostholding,iris,monitoring,nix-builder,pawpatch,peer2peer,psychoboost,secrets ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBPCT44C97el9I8q3ZN/R2XZ6girjpj7cPYGmEOJHkUOxfxcJNVh59H06CoHbSPOKtOIj5sXiHukE8tenm7eeYbUeWJ0huWy9w34tJTAfVvGtSehrzvzNSDtDPPSgVWfi2A==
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
