{
  system = "x86_64-linux";
  user = {
    name = "themis";
    fullname = "Themis";
  };

  type = "server";

  tags = [ "tag:themis" ];

  fleet = {
    member = true;
    role = "server";
    location = "hetzner";
  };

  # Hetzner Cloud CX33 (4 vCPU shared, 8 GB RAM, 80 GB disk; the size is the Hetzner console's,
  # re-read it with `lsblk` and `free` on the installer): the box that serves the production
  # sites of clients, Orakel first. The old `primary-server` is reinstalled as this host.
  # hestia keeps what must always be up (mail, Odoo); docs/themis.md has the split and the
  # install steps.
  #
  # Same platform as hestia, so the same hardware block (the NixOS wiki's Hetzner Cloud
  # guide): MBR, a separate /boot (ext4, legacy BIOS boot), a real swap partition, then / on
  # the rest. Network comes from Hetzner's own DHCP (the repo default); Tailscale carries
  # fleet and admin traffic once enrolled. `tag:themis` has to be in the Tailscale policy's
  # tagOwners (owned by tag:nixos) before the host can join with it.
  #
  # Nothing is served yet. The sites come in the PR that adds the Orakel flake input, because a
  # private flake input has to reach every server's credentials first (docs/themis.md).
  options = { };

  config =
    { lib, modulesPath, ... }:
    {
      imports = [ (modulesPath + "/profiles/qemu-guest.nix") ];

      bootloader = "grub";
      boot.loader.grub.device = lib.mkForce "/dev/sda";
      boot.initrd.availableKernelModules = [
        "ahci"
        "xhci_pci"
        "virtio_pci"
        "virtio_scsi"
        "sd_mod"
        "sr_mod"
        "ext4"
      ];
      services.qemuGuest.enable = true;

      fileSystems."/" = {
        device = "/dev/disk/by-label/nixos";
        fsType = "ext4";
      };
      fileSystems."/boot" = {
        device = "/dev/disk/by-label/boot";
        fsType = "ext4";
      };

      swapDevices = [ { device = "/dev/disk/by-label/swap"; } ];
    };
}
