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
    # Odoo (docs/mail.md). Mailboxes (Q14): the three Odoo needs (catchall, bounce,
    # odoo) plus `thijs` and `noreply`. `noreply` is the submission login for the
    # owner's web apps (587, STARTTLS); nobody reads its mailbox.
    # No relay: hestia delivers directly. Hetzner lifted the outbound 25 limit on
    # this host (checked from hestia on 2026-12-02: a real 220 banner from
    # gmail-smtp-in.l.google.com:25), hence `outbound25Open`. If Gmail or Outlook
    # later junk the mail, set `relay` (docs/mail.md). The open items are in
    # docs/hestia-odoo-mail-owner-tasks.md.
    hosting.mail = {
      enable = true;
      outbound25Open = true;
      domain = "vanwaaijproductions.com";
      hostName = "mail.vanwaaijproductions.com";
      # Webmail (Q18, decided 2026-12-01/02): Bulwark Lite, served by Stalwart
      # itself at https://mail.vanwaaijproductions.com/webmail - docs/mail.md.
      webmail = "bulwark";
      accounts = {
        thijs = {
          admin = true;
        };
        noreply = { };
      };
    };

    # The public IPv4 Hetzner gave this server, written down once: the monitor's probe
    # of port 25 uses the address rather than a name (modules/server/monitoring/
    # exporters.nix), and so do the SPF and reverse-DNS records in
    # docs/hestia-mail-dns.md. There is no public IPv6.
    homelab.monitoring.publicAddress = "157.90.114.18";

    # hestia has no `homelab.lan.address` (Hetzner Cloud, not a Proxmox VM on the LAN),
    # so it is reached over the tailnet instead (owner decision 2026-11-30, option a):
    # the monitor scrapes hestia's exporters and accepts hestia's journal push at
    # hestia's own Tailscale IP, and hestia's firewall and Alloy accept/push to the
    # monitor's Tailscale IP rather than its LAN address. Both are stable per-node
    # Tailscale IPs (`tailscale status` on 2026-11-30); a MagicDNS name is not usable
    # here because the firewall rules below key on addresses, not names. Needs the
    # Tailscale grants in docs/hestia-odoo-mail-owner-tasks.md before either direction
    # actually passes traffic.
    homelab.monitoring.address = "100.122.177.35"; # hestia's own tailnet IP
    homelab.monitoring.serverAddress = "100.124.151.3"; # the monitor's tailnet IP

    # Nightly restic of the Odoo and Stalwart databases, Odoo's filestore and the DKIM
    # key, to a Hetzner Storage Box sub-account of this host's own - never the homelab's
    # (docs/hestia-restore.md). Off until the owner has created that sub-account and its
    # three 1Password items; the module refuses to be enabled without the values, which
    # is why this is commented out rather than set to false
    # (docs/hestia-odoo-mail-owner-tasks.md).
    # hosting.backup.enable = true;
    # hosting.backup.storageBox = { user = "uXXXXXX-subN"; host = "uXXXXXX-subN.your-storagebox.de"; hostKey = "ssh-ed25519 AAAA…"; };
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
