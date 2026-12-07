{
  lib,
  stdenv,
  fetchurl,
  unzip,
  autoPatchelfHook,
  makeWrapper,
  vulkan-loader,
}:
stdenv.mkDerivation (finalAttrs: {
  pname = "speech-cpp";
  version = "0.12.0";

  # The project's own Linux Vulkan release: one `speech` executable (ggml linked in
  # statically, the C++ runtime too) and libspeech. Needs only glibc and the Vulkan
  # loader, which autoPatchelfHook wires up. Models are not in the package: `speech`
  # downloads them on first use into ~/.cache/speech.cpp/models.
  src = fetchurl {
    url = "https://github.com/nyosegawa/speech.cpp/releases/download/v${finalAttrs.version}/speech-${finalAttrs.version}-linux-x64-vulkan.zip";
    hash = "sha256-4hiyCHRI2Oa4Xygf8Lqdx+o8YAw1p97QMxObb/y3DHE=";
  };

  sourceRoot = ".";
  nativeBuildInputs = [
    unzip
    autoPatchelfHook
    makeWrapper
  ];
  buildInputs = [
    vulkan-loader
    stdenv.cc.cc.lib
  ];

  dontConfigure = true;
  dontBuild = true;
  dontStrip = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 speech $out/bin/.speech-unwrapped
    install -Dm755 libspeech.so.4 $out/lib/libspeech.so.4
    ln -s libspeech.so.4 $out/lib/libspeech.so
    install -Dm644 speech.h $out/include/speech.h
    # `speech` checks for a newer release and offers to replace itself; the store is
    # read-only and versions move with this file.
    makeWrapper $out/bin/.speech-unwrapped $out/bin/speech --set SPEECH_NO_UPDATE_CHECK 1
    runHook postInstall
  '';

  meta = {
    description = "Speech models (TTS, STT, full-duplex dialogue such as Haru) on ggml, CLI and server";
    homepage = "https://github.com/nyosegawa/speech.cpp";
    license = lib.licenses.mit;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = [ "x86_64-linux" ];
    mainProgram = "speech";
  };
})
