{
  lib,
  stdenv,
  stdenvNoCC,
  fetchurl,
  autoPatchelfHook,
  unzip,
  versionCheckHook,
  writableTmpDirAsHomeHook,
}:
let
  version = "2.7.0";

  assets = {
    x86_64-linux = {
      name = "opencode-linux-x64.tar.gz";
      hash = "sha256-2jB5rQqA+ixMdRrFoU4db3h38lKcvEF6A5/lY+cXHGA=";
    };
    aarch64-linux = {
      name = "opencode-linux-arm64.tar.gz";
      hash = "sha256-Fe006/aCVqhrgIzL2Z0y6atlQYZIfAbYGZrLZi7bSYo=";
    };
    x86_64-darwin = {
      name = "opencode-darwin-x64.zip";
      hash = "sha256-1t5/+cLSMNHbew73vmuUxYbGv4jHGbmyw1voSbh4EGE=";
    };
    aarch64-darwin = {
      name = "opencode-darwin-arm64.zip";
      hash = "sha256-JBuEajAIxrXKCR9Q2c7c/OvSGymNUem4PEUbsoIaBVw=";
    };
  };

  asset =
    assets.${stdenvNoCC.hostPlatform.system}
      or (throw "opencode: no release asset for system ${stdenvNoCC.hostPlatform.system}");
in
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "opencode";
  inherit version;

  src = fetchurl {
    url = "https://github.com/anomalyco/opencode/releases/download/v${version}/${asset.name}";
    inherit (asset) hash;
  };

  sourceRoot = ".";
  dontStrip = true;
  nativeBuildInputs =
    lib.optionals stdenv.hostPlatform.isLinux [ autoPatchelfHook ]
    ++ lib.optionals stdenv.hostPlatform.isDarwin [ unzip ];

  installPhase = ''
    runHook preInstall
    install -Dm755 opencode "$out/bin/opencode"
    runHook postInstall
  '';

  nativeInstallCheckInputs = [
    versionCheckHook
    writableTmpDirAsHomeHook
  ];
  versionCheckKeepEnvironment = [ "HOME" ];
  doInstallCheck = true;

  meta = {
    description = "Open-source terminal AI coding agent";
    homepage = "https://opencode.ai";
    license = lib.licenses.mit;
    platforms = builtins.attrNames assets;
    mainProgram = "opencode";
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
})
