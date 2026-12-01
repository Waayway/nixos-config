{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
}:
let
  version = "1.5.21";

  # Google publishes one tarball per platform, holding a single `antigravity`
  # binary (the installer renames it to `agy`). Version, URL and sha512 come from
  # https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/<platform>.json;
  # bump all three together.
  sources = {
    x86_64-linux = {
      url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.21-6662629461196800/linux-x64/cli_linux_x64.tar.gz";
      hash = "sha512-vHBMBTnxXc9vmwZhpooqXBjWPvXocGG2dyAODC9Ey5OriSD9PbYJzVSwYVWWIHNJVREv3GSQDdqnxIrWIdwGrg==";
    };
  };
in
stdenv.mkDerivation {
  pname = "agy";
  inherit version;

  src = fetchurl sources.${stdenv.hostPlatform.system};

  nativeBuildInputs = [ autoPatchelfHook ];

  # The only dynamic dependency is glibc; autoPatchelfHook points the
  # interpreter and RPATH at the stdenv's.
  sourceRoot = ".";
  dontConfigure = true;
  dontBuild = true;
  # A stripped Go binary; stripping again only costs time.
  dontStrip = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 antigravity $out/bin/agy
    runHook postInstall
  '';

  meta = {
    description = "Antigravity CLI, Google's terminal coding agent";
    homepage = "https://antigravity.google/docs/cli";
    license = lib.licenses.unfree;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = builtins.attrNames sources;
    mainProgram = "agy";
  };
}
