{
  config,
  lib,
  pkgs,
  hostPlatform,
  ...
}:
# Haru-4B (higurashi-ai/Haru-4B), a full-duplex speech-to-speech model, run on this PC's
# GPU through speech.cpp (pkgs/speech-cpp, Vulkan, no CUDA). It is a research base model
# for talking with a character on the PC: it is not the Hermes agent and has no tools.
#
# Off until asked: the `haru` user service is not wanted by any target, so nothing runs
# and no GPU memory is held until you start it. `haru` (also the "Haru" launcher entry)
# starts it and opens the page; `haru-stop` (or the entry's "Stop" action) stops it. The
# model is fetched on the first start into ~/.cache/speech.cpp/models.
#
# Local-only: the server listens on 127.0.0.1, which is also what lets the browser give
# the page the microphone. Use headphones, or the model hears itself.
let
  cfg = config.workstation.haru;
  url = "http://127.0.0.1:${toString cfg.port}";

  haru = pkgs.writeShellApplication {
    name = "haru";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.libnotify
      pkgs.systemd
      pkgs.xdg-utils
    ];
    text = ''
      if ! curl -sf ${url}/health > /dev/null; then
        notify-send -a Haru "Starting Haru" "The first start downloads the model (about 7 GB)." || true
        systemctl --user start haru.service
        # speech serve listens once the model is loaded; the first start also downloads it.
        for _ in $(seq 3600); do
          curl -sf ${url}/health > /dev/null && break
          systemctl --user is-active --quiet haru.service || {
            notify-send -a Haru "Haru stopped" "See: journalctl --user -u haru" || true
            exit 1
          }
          sleep 1
        done
      fi
      xdg-open ${url}
    '';
  };

  haruStop = pkgs.writeShellApplication {
    name = "haru-stop";
    runtimeInputs = [ pkgs.systemd ];
    text = ''
      systemctl --user stop haru.service
    '';
  };

  launcher = pkgs.makeDesktopItem {
    name = "haru";
    desktopName = "Haru";
    comment = "Talk with Haru-4B on this PC's GPU";
    exec = "haru";
    icon = "audio-input-microphone";
    categories = [
      "AudioVideo"
      "Audio"
    ];
    actions.stop = {
      name = "Stop Haru";
      exec = "haru-stop";
    };
  };
in
lib.optionalAttrs hostPlatform.isLinux {
  options.workstation.haru = {
    enable = lib.mkEnableOption "Haru-4B voice conversation on this PC's GPU, started by hand";
    model = lib.mkOption {
      type = lib.types.str;
      default = "haru-4b:q8_0";
      description = ''
        Model name from `speech models`. q8_0 (6.6 GB) is the one speech.cpp's docs
        recommend; F16 is `haru-4b`, smaller types are q6_k, q5_k and q4_k.
      '';
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 8998;
      description = "Port on 127.0.0.1 (8998 is Haru's own demo port).";
    };
    device = lib.mkOption {
      type = lib.types.str;
      default = "auto";
      description = ''
        `auto` takes the first GPU. With an integrated GPU as well, name the card as
        `speech devices` lists it.
      '';
    };
    maxSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 600;
      description = "Longest conversation, in seconds; it sets the memory kept for the keys and values.";
    };
  };

  config = lib.mkIf (cfg.enable && !hostPlatform.isServer) {
    environment.systemPackages = [
      pkgs.speech-cpp
      haru
      haruStop
      launcher
    ];

    # No wantedBy: nothing starts it but `haru`.
    systemd.user.services.haru = {
      description = "Haru-4B voice conversation (speech.cpp)";
      serviceConfig = {
        ExecStart = lib.escapeShellArgs [
          (lib.getExe pkgs.speech-cpp)
          "serve"
          cfg.model
          "--host"
          "127.0.0.1"
          "--port"
          (toString cfg.port)
          "--device"
          cfg.device
          "--max-seconds"
          (toString cfg.maxSeconds)
        ];
      };
    };
  };
}
