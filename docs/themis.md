# themis: client production on Hetzner

themis is the old `primary-server`, reinstalled with NixOS and renamed. It serves the
production sites of clients. Orakel is the first.

| Host | Hetzner | What it does |
|---|---|---|
| hestia | CX23, 2 vCPU, 4 GB | Things that must always be up: mail (Stalwart), Odoo, small backends |
| themis | CX33, 4 vCPU, 8 GB (check on the installer) | Production sites of clients, starting with Orakel |

The names are Greek: Hestia is the hearth (home, always burning). Themis is order and
fair dealing (what you owe clients).

## What this change does, and what it does not

Does: adds the host file `hosts/servers/themis.nix`. It is a plain Hetzner Cloud server
with the same hardware block as hestia, in the fleet (`fleet = { member = true; role = "server"; location = "hetzner"; }`, `tag:themis`).

Does not: serve anything. No Traefik, no Orakel, no backup job yet. They come in the next
change, for one reason: the Orakel repositories are private. A flake input on a private
repo must be readable by **every** server before a commit with that input is promoted
(`modules/server/secrets/github.nix`). Mixing it into the change that creates the host
would block the reinstall behind that rollout.

So the order is:

1. This change: merge, promote. The host exists in the flake, so the installer can build
   it and Lodestar can manage it.
2. Reinstall (below). themis comes up empty and joins the tailnet.
3. Next change: the Orakel input, public Traefik for `hetorakeltheater.nl`, the nightly
   backup, monitoring.

Until step 3 is live, the current Orakel keeps running on hestia
(`docs/orakel-hestia-temporary.md`).

## Before you wipe primary-server

- [ ] The data of the old Orakel is backed up and the copy is restored once somewhere.
- [ ] If `hetorakeltheater.nl` still points at primary-server, move it first. The
      temporary hestia setup describes the switch. After the wipe, the rollback is gone.
- [ ] `docs/orakel-hestia-temporary.md` step 5: hestia's own backup of that data works.

## Owner tasks

Only you can do these. The agent cannot reach the Tailscale policy, the Hetzner console or
1Password.

| When | Task |
|---|---|
| Before the first boot | Add `tag:themis` to `tagOwners` in the Tailscale policy, owned by `tag:nixos` (`AGENTS.md`, Gotchas). Without it the host cannot join with its tag. |
| Before the first boot | Add `tag:themis` to the read-only SSH grant and the `sshTests` for `tag:iris` (`docs/lodestar.md`, iris additions), so the agent can look at the host. |
| Install | Rename the server `primary-server` to `themis` in the Hetzner console. Rebuild it from the stock NixOS minimal ISO (see below). |
| Install | Put the opnix token on the host: `sudo opnix token set` (`AGENTS.md`, Secrets). Without it `opnix-secrets` fails, and so does Tailscale's auth key. |
| After enrolment | Delete the old `primary-server` device in the Tailscale admin console. |
| After enrolment | `homelab.monitoring.address` of themis = its new Tailscale IP, plus the monitor grants (`docs/monitoring.md`, "Adding something"). Done in the next change, when the IP is known. |
| Next change | Hetzner Storage Box sub-account and its 1Password items for the backup, same as hestia (`docs/hestia-odoo-mail-owner-tasks.md`). |

## Install

Follow the skill steps, not a copy of hestia's history. In short:

1. Merge this change into `unstable` and promote it to `stable`
   (`git log origin/stable..origin/unstable` lists what ships).
2. Hetzner console: rebuild themis from the NixOS minimal ISO, with your SSH key selected.
   On the installer, read `lsblk`, `free`, `test -d /sys/firmware/efi`. The host file
   assumes BIOS boot and `/dev/sda`. If anything differs, fix the host file before you
   partition.
3. Partition as the NixOS wiki's Hetzner guide says: MBR, `/boot` (label `boot`), swap
   (label `swap`), `/` (label `nixos`). Mount under `/mnt`.
4. Build the system on a strong machine and push it into `/mnt` with `nix copy`
   (the Rust packages of the fleet manager are slow to build on a CX box).
5. `nixos-install --root /mnt --flake github:Waayway/nixos-config/stable#themis --no-root-passwd`
   at the same commit that was built.
6. Reboot. Place the opnix token. Check `tailscale status` shows `themis` with `tag:themis`.
7. Lodestar: `lodestar status` lists themis; if its last apply says `fetch_failed`, clone
   `stable` into `~/.flake` once as the host user.

Not verified yet: the disk device and boot mode of the CX33. It is the same product line
as hestia's CX23, so the host file copies hestia's, but only the installer can confirm it.
