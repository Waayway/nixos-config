{
  system = "x86_64-linux";
  user = {
    name = "hestia";
    fullname = "Hestia";
  };

  type = "server";

  tags = [ "tag:hestia" ];

  fleet = true;

  # Hetzner Cloud CX23 (2 vCPU shared, 4 GB RAM, 40 GB disk) — the app-hosting
  # platform node (docs/plans/2026-11-10-lodestar-hosting-platform-design.md).
  # Not a Proxmox VM: no useDefaultHardware/netInterface, and the partition
  # scheme follows the NixOS wiki's Hetzner Cloud guide
  # (https://wiki.nixos.org/wiki/Install_NixOS_on_Hetzner_Cloud), not the
  # Proxmox single-ext4-root pattern: MBR, a separate /boot (ext4, legacy
  # BIOS boot), a real swap partition, then / on the rest. Network comes from
  # Hetzner's own DHCP (the repo default), Tailscale carries fleet/admin
  # traffic once enrolled. `tag:hestia` still needs adding to the Tailscale
  # policy's tagOwners (owned by tag:nixos) before it can actually join with
  # this tag.
  options = {
    hosting.traefik = {
      enable = true;
      servicePrefix = "hestia-";
      # Smoke test for the tailnet path (Service -> Traefik -> backend); drop once a
      # real app is routed.
      routes.whoami.backend = "http://127.0.0.1:8000";
      # The internet-facing side, for odoo.vanwaaijproductions.com: ports 80 and 443
      # and a Let's Encrypt certificate per site over HTTP-01. The DNS A record has
      # to exist before the first start, or ACME keeps failing
      # (docs/hestia-odoo-mail-owner-tasks.md).
      public = {
        enable = true;
        acme.email = "thijs@vanwaaij.com";
      };
    };

    # Odoo 19 Community, the invoicing system of vanwaaijproductions.com
    # (docs/odoo.md, docs/plans/2026-11-30-odoo-mail-peppol-design.md).
    hosting.odoo.enable = true;

    # Mail for vanwaaijproductions.com: Stalwart on 25, 587 and 993, wired into
    # Odoo (docs/mail.md). The mailbox list is still an owner decision (Q14), so
    # only the three mailboxes Odoo needs exist; `hosting.mail.relay` is still
    # null (Q16), which the module warns about because Hetzner blocks outbound
    # 25 on this host. Both are in docs/hestia-odoo-mail-owner-tasks.md.
    hosting.mail = {
      enable = true;
      domain = "vanwaaijproductions.com";
      hostName = "mail.vanwaaijproductions.com";
    };
  };

  config =
    { lib, modulesPath, ... }:
    {
      imports = [ (modulesPath + "/profiles/qemu-guest.nix") ];

      services.whoami = {
        enable = true;
        port = 8000;
      };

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
