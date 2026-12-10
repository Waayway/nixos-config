# themis: client production on Hetzner

themis is the old `primary-server`, reinstalled with NixOS and renamed. It serves the
production sites of clients. Orakel is the first.

| Host | Hetzner | What it does |
|---|---|---|
| hestia | CX23, 2 vCPU, 4 GB | Things that must always be up: mail (Stalwart), Odoo, small backends |
| themis | CX33, 4 vCPU, 8 GB (check on the installer) | Production sites of clients, starting with Orakel |

The names are Greek: Hestia is the hearth (home, always burning). Themis is order and
fair dealing (what you owe clients).

## What it does

| What | Where |
|---|---|
| The host: a plain Hetzner Cloud server with the same hardware block as hestia, in the fleet (`fleet = { member = true; role = "server"; location = "hetzner"; }`, `tag:themis`) | `hosts/servers/themis.nix` |
| Public Traefik on 80 and 443, a Let's Encrypt certificate per site (HTTP-01), Cloudflare's addresses trusted for the visitor's address | `modules/server/hosting/traefik.nix`, `docs/orakel-hosting.md` |
| Orakel production (`hetorakeltheater.nl`) and staging (`staging.hetorakeltheater.nl`, behind a password), both behind Cloudflare | `modules/server/hosting/orakel.nix`, `docs/orakel-hosting.md` |
| Backup: the module's hourly database snapshots stay on the host; restic copies them and the uploads to the Storage Box every night at 03:30 | `docs/orakel-restore.md` |
| Monitoring: the monitor scrapes the host over the tailnet, probes both `/api/health` addresses from outside, and watches the backup's Healthchecks check | `docs/monitoring.md` |

The Orakel program comes from the Orakel repository's own flake (the inputs `orakel` and
`orakel-staging`, `flake.nix`). That repository is private. A flake input on a private
repository must be readable by **every** server before a commit with that input is promoted
(`modules/server/secrets/github.nix`, the `github-readonly` item). Apply that to every server
first, then promote.

The host evaluates and builds as it is. The two Turnstile site keys and the two e-mail
allow-lists are not Nix values: they are lines of the `env` field of the two Orakel vault
items, and the backend refuses to start without an allow-list until `production.open`
(`docs/orakel-hosting.md`, "What the env field holds").

Until themis serves the site, the current Orakel keeps running on hestia
(`docs/orakel-hestia-temporary.md`).

## Before you wipe primary-server

- [ ] The data of the old Orakel is backed up and the copy is restored once somewhere.
- [ ] If `hetorakeltheater.nl` still points at primary-server, move it first. The
      temporary hestia setup describes the switch. After the wipe, the rollback is gone.
- [ ] `docs/orakel-hestia-temporary.md` step 5: hestia's own backup of that data works.

## Owner tasks

Only you can do these. The agent cannot reach the Tailscale policy, the Hetzner console,
Cloudflare or 1Password.

| When | Task |
|---|---|
| Before the first boot | Add `tag:themis` to `tagOwners` in the Tailscale policy, owned by `tag:nixos` (`AGENTS.md`, Gotchas). Without it the host cannot join with its tag. |
| Before the first boot | Add `tag:themis` to the read-only SSH grant and the `sshTests` for `tag:iris` (`docs/lodestar.md`, iris additions), so the agent can look at the host. |
| Install | Rename the server `primary-server` to `themis` in the Hetzner console. Rebuild it from the stock NixOS minimal ISO (see below). |
| Install | Put the opnix token on the host: `sudo opnix token set` (`AGENTS.md`, Secrets). Without it `opnix-secrets` fails, and so does Tailscale's auth key. |
| After enrolment | Delete the old `primary-server` device in the Tailscale admin console. |
| After enrolment | The monitor's grants (`docs/monitoring.md`, "Adding something"): `tag:monitor` to `tag:themis` on tcp:9100 and `tag:themis` to `tag:monitor` on tcp:3100. The host file already has both tailnet addresses; until the grants exist, nothing passes. |
| Before promoting | `github-readonly` applied to every server (above). |
| Before the first start | The 1Password items of `docs/orakel-hosting.md`: `orakel-production`, `orakel-staging` (their `env` field holds the Turnstile site key and the e-mail allow-list next to the secrets; without an allow-list the backend does not start), `restic-themis`. The Storage Box needs nothing new: themis uses hestia's sub-account and key, with its own repository (the trade-off is written in `hosts/servers/themis.nix`). |
| Before the first start | Cloudflare: both names proxied, "Full (strict)", nothing redirecting `/.well-known/acme-challenge/` (`docs/orakel-hosting.md`). The A records have to exist before Traefik starts. |
| After the first apply | Create `healthchecks-themis-backup` in 1Password (`url` = the check's ping URL). The monitor creates the check `homelab-themis-backup` on its next apply. Then run the drill of `docs/orakel-restore.md` once. |
| Later | `hosting.orakel.production.open = true` opens the site, and the `EMAIL_ALLOWLIST` line leaves production's `env` field (`docs/orakel-hosting.md`, "Opening the site later"). |

## Install

Follow the skill steps, not a copy of hestia's history. The flake builds themis as it is
(step 4 needs nothing from the owner); the Orakel units start once the 1Password items
exist with their `env` lines. In short:

1. Merge the change into `unstable` and promote it to `stable`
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
