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
  # What it serves: Orakel production (hetorakeltheater.nl) and staging, behind Cloudflare's
  # proxy, on this host's own public IP (modules/server/hosting/orakel.nix).
  options = {
    hosting.traefik = {
      enable = true;
      servicePrefix = "themis-";
      # Ports 80 and 443 and a Let's Encrypt certificate per site over HTTP-01, as on hestia.
      # The DNS records have to exist before the first start, or ACME keeps failing.
      public = {
        enable = true;
        acme.email = "thijs@vanwaaij.com";
      };
    };

    # ---- values only the owner can give ----------------------------------------------------
    # None of these has a default, and none is guessed: while one is `null` or empty,
    # evaluating this host stops with a message that names it (the application refuses to
    # start production without them). Production stays closed until `production.open`: no
    # scheduler, mail only to its allow-list.
    hosting.orakel = {
      enable = true;
      # The mail account the site has always sent from (mail.host); the password is in the
      # `env` field of the 1Password items.
      smtp = {
        host = "h57.mijn.host";
        port = 587;
        user = "noreply@hetorakeltheater.nl";
        fromName = "Stichting Het Orakel Theater Producties";
        fromEmail = "noreply@hetorakeltheater.nl";
      };
      production = {
        turnstileSiteKey = null;
        emailAllowlist = [ ];
        # open = true;  # the one edit that opens the site
      };
      staging = {
        turnstileSiteKey = null;
        emailAllowlist = [ ];
      };
    };
    # ----------------------------------------------------------------------------------------

    # The public IPv4 Hetzner gave this server (read from the host itself on 2026-12-09).
    # There is no public IPv6 in use.
    homelab.monitoring.publicAddress = "46.225.24.182";

    # Like hestia, no LAN: the monitor reaches this host and takes its journal over the
    # tailnet (docs/monitoring.md, "Adding something"). Both are stable per-node Tailscale
    # IPs; the firewall rules key on addresses, not names. Needs the Tailscale grants for
    # tag:themis before either direction passes traffic.
    homelab.monitoring.address = "100.107.212.67"; # this host's own tailnet IP
    homelab.monitoring.serverAddress = "100.124.151.3"; # the monitor's tailnet IP

    # Nightly restic of production's database and uploads (docs/hestia-restore.md has the
    # runbook, the repository name aside). The Storage Box is the one hestia already uses
    # (same sub-account, same key, same host key), with a repository of its own: the folder
    # `restic/themis`, the unit `restic-themis`, the password item `restic-themis`. Staging
    # is not backed up. Trade-off the owner chose: a stolen key from either of the two
    # internet-facing hosts can delete the other's backups.
    hosting.backup = {
      enable = true;
      repository = "themis";
      storageBox = {
        user = "u592252-sub3";
        host = "u592252-sub3.your-storagebox.de";
        hostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIICf9svRenC/PLKIL9nk6K/pxQgoiFC41wTNvoIncOxs";
      };
      healthchecksReference = "op://Homelab/healthchecks-themis-backup/url";
      sqlite.orakel = "/var/lib/orakel/orakel.db";
      sqliteAsOwner = true;
      extraPaths = [ "/var/lib/orakel/uploads" ];
    };
  };

  config =
    {
      inputs,
      lib,
      modulesPath,
      tools,
      ...
    }:
    {
      imports = [
        (modulesPath + "/profiles/qemu-guest.nix")
        # The Orakel site's own module (its `services.orakel` options): only this host imports
        # it, because the input is a private repository (docs/themis.md).
        inputs.orakel.nixosModules.default
      ];

      # Cloudflare proxies both Orakel names, so every request reaches Traefik from one of its
      # edge addresses. Traefik believes the visitor's address in the forwarded headers only from
      # these, and the application is told to trust the same list (hosting.orakel).
      hosting.traefik.public.trustedForwarders = (tools.cloudflareRanges { }).all;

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
