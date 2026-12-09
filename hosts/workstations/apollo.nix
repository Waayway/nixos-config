# apollo — personal MacBook Pro 14"
#
# Hardware:
#   Model:    MacBook Pro 14" (MacBookPro18,3, MKGR3N/A)
#   Chip:     Apple M1 Pro — 8 cores (6 performance + 2 efficiency)
#   Memory:   16 GB
#   OS:       macOS 26.3.1 (build 25D2128)
#
# Shared darwin defaults (dock, finder, trackpad, etc.) live in
# modules/workstation/darwin/system.nix and mirror the real settings on this machine.
# Put host-specific overrides in `config` below.
{
  system = "aarch64-darwin";
  user = {
    name = "thijsvw";
    fullname = "Thijs van Waaij";
  };

  type = "macbook";

  # Managed by Lodestar (docs/lodestar.md); workstations follow `unstable`.
  fleet = {
    member = true;
    role = "workstation";
    location = "home";
  };

  options = {
    home-manager.enable = true;
    workstation.development.postgres.enable = false;
    workstation.apps = {
      browsers = {
        enable = true;
        chromium.enable = false;
      };
      communication = {
        enable = true;
        telegram.enable = false;
      };
      media = {
        enable = true;
        tidal.enable = false;
        obs.enable = false;
        krita.enable = false;
      };
      ai = {
        enable = true;
        claude-code.enable = false;
        opencode.enable = false;
        lm-studio.enable = false;
        ollama.enable = false;
      };
      editors = {
        enable = true;
        cursor.enable = false;
        android-studio.enable = false;
      };
      database = {
        enable = true;
        pgadmin.enable = false;
      };
      containers.enable = true;
      electronics.enable = true;
      audio.enable = true;
      fabrication.enable = true;
    };
  };

  config =
    { ... }:
    {
      # Apple Virtualization Linux builder — lets Linux derivations build
      # locally (used by the nixos-server-config flake). On Apple Silicon
      # the VM is aarch64 NixOS; binfmt-qemu lets it also build x86_64
      # (Proxmox VMs are x86_64).
      nix.linux-builder.enable = true;
      nix.linux-builder.systems = [
        "aarch64-linux"
        "x86_64-linux"
      ];
      nix.linux-builder.config = {
        boot.binfmt.emulatedSystems = [ "x86_64-linux" ];
      };

      # Host-specific darwin settings go here. Example overrides:
      #
      #   system.defaults.dock.tilesize = 56;
      #   homebrew.casks = [ "some-extra-cask" ];
    };
}
