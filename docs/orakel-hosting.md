# Orakel on themis

themis (`hosts/servers/themis.nix`) runs Orakel Theater: the production site
`hetorakeltheater.nl` and a staging site `staging.hetorakeltheater.nl`. The wiring is
`modules/server/hosting/orakel.nix`. The program itself comes from the Orakel repository's
own NixOS module (`services.orakel`); this repo only says where it runs and how it is
reached. Backups and restores are in `docs/orakel-restore.md`. The host in general is in
`docs/themis.md`.

## What runs where

Both instances run on this one host. Each has a backend (the Go program, the API) and a
frontend (Next.js). Nothing but Traefik listens on a public address.

| | Production | Staging |
|---|---|---|
| Name | `hetorakeltheater.nl` | `staging.hetorakeltheater.nl` (behind a password) |
| Backend unit, port | `orakel-backend`, `127.0.0.1:8080` | `orakel-staging-backend`, `127.0.0.1:8081` |
| Frontend unit, port | `orakel-frontend`, `127.0.0.1:3000` | `orakel-staging-frontend`, `127.0.0.1:3001` |
| User and group | `orakel` | `orakel-staging` |
| State | `/var/lib/orakel` (`orakel.db`, `uploads/`) | `/var/lib/orakel-staging` |
| Hourly snapshots of the database | `orakel-backup.timer` into `/var/lib/orakel-backup` | none |
| Mollie key | live | test (`allowTestPaymentKey`) |
| Scheduler | off until `production.open` | always off |
| E-mail | only `production.emailAllowlist` until `production.open` | only `staging.emailAllowlist`, always |
| Program built from | the `orakel` flake input | the `orakel-staging` flake input |
| Control | `orakel-ctl`, `orakel-restore` | `orakel-ctl-staging`, `orakel-restore-staging` |

Both run with `appEnv = "production"`. The application only requires its captcha and mail
settings in that mode, and staging has to rehearse exactly that.

Other units that matter:

| Unit | What |
|---|---|
| `traefik.service` | The only public listener: 80 and 443. Certificates from Let's Encrypt over HTTP-01. |
| `orakel-backup.service` and `.timer` | The module's hourly database snapshot (production only). |
| `restic-themis.service` and `.timer` | The nightly off-host backup, 03:30 (`docs/orakel-restore.md`). |
| `opnix-secrets.service` | Fetches the secrets below from 1Password before the units start. |

The firewall opens TCP 22, 80 and 443 and nothing else, no UDP. The monitor reaches the host
over the tailnet, at its own tailnet address only (`docs/monitoring.md`).

## How a request travels

1. The visitor's browser talks to **Cloudflare** (both names are proxied: orange cloud).
   Cloudflare ends the visitor's TLS.
2. Cloudflare connects to themis's public address (`46.225.24.182`) on 443. Traefik answers
   with its Let's Encrypt certificate. Cloudflare checks it ("Full (strict)").
3. Traefik picks the site by the `Host` header.
4. A path under **`/api`** goes straight to the backend (8080 or 8081). The backend must see
   the request itself: its rate limits key on the client address.
5. Everything else goes to the frontend (3000 or 3001), which calls the backend on loopback.
6. The staging site asks for a password first (basic auth, realm "Orakel staging"). Two
   paths are exempt, because the caller cannot send a password: `/api/health` (the monitor)
   and `/api/tickets/webhook` (Mollie).

**The visitor's address.** Every request reaches Traefik from a Cloudflare address.
Traefik believes the forwarded headers only from Cloudflare's published ranges
(`tools/cloudflareRanges.nix`, on both public entrypoints, never on the loopback one). The
backend is told to trust the same list (`TRUSTED_PROXIES`, set from
`hosting.orakel.trustedProxies`). An assertion keeps the two lists equal. Cloudflare's
ranges change rarely; the header of `tools/cloudflareRanges.nix` says how to fetch them
again.

## Cloudflare

| Setting | Value |
|---|---|
| DNS | `hetorakeltheater.nl` and `staging.hetorakeltheater.nl`: A records to `46.225.24.182`, both **proxied**. No IPv6 record (the host has none in use). |
| SSL/TLS mode | **Full (strict)**. Traefik has a real certificate, so strict works. |
| Redirects | Nothing may redirect `/.well-known/acme-challenge/`. Let's Encrypt asks for the certificate over plain HTTP through Cloudflare (HTTP-01), and a redirect rule or "Always Use HTTPS" that catches that path stops the renewal. Exclude that path from the rule. |

The DNS records have to exist before Traefik's first start, or ACME keeps failing. If a
certificate is stuck, look at `journalctl -u traefik -e`.

## Secrets (1Password, vault Homelab)

Fetched by opnix (`AGENTS.md`, "Secrets"). Root-owned, mode 0400, never in the Nix store.
The item and field names are the `vault` table at the top of
`modules/server/hosting/orakel.nix`: change one there, not in two places.

| Item | Field | What | Read by |
|---|---|---|---|
| `orakel-production` | `env` | `SECRET_KEY`, `SMTP_PASSWORD`, `TURNSTILE_SECRET` as `KEY=VALUE` lines | `orakel-backend` |
| `orakel-production` | `mollie-api-key` | The live Mollie key | `orakel-backend` |
| `orakel-production` | `revalidate-secret` | 64 hex characters (the module refuses fewer than 32) | `orakel-backend`, `orakel-frontend` |
| `orakel-staging` | `env` | Same lines, staging's own values | `orakel-staging-backend` |
| `orakel-staging` | `mollie-api-key` | A Mollie **test** key | `orakel-staging-backend` |
| `orakel-staging` | `revalidate-secret` | 64 hex characters | `orakel-staging-backend`, `orakel-staging-frontend` |
| `orakel-staging` | `htpasswd` | Users and password hashes for the staging site | Traefik |
| `restic-themis` | `password` | The backup repository's password. Losing it loses every backup. | `restic-themis` |
| `healthchecks-themis-backup` | `url` | Ping URL of the check `homelab-themis-backup` | `restic-themis` |
| `storagebox-hestia` | `private key` | SSH key of the Storage Box sub-account (shared with hestia) | `restic-themis` |

A change in 1Password reaches the host at the next switch and restarts the units that read
it. A new item name needs the matching edit in the `vault` table.

## Values only the owner can give

The marked block `# ---- values only the owner can give ----` in `hosts/servers/themis.nix`.
None of them has a default and none is guessed. While one is `null` or empty, evaluating
themis stops with a message that names it, because the application refuses to start
production without them. This is on purpose: `nix flake check` reports themis as failing
until the block is filled.

| Option | Needed for |
|---|---|
| `smtp.host`, `smtp.user`, `smtp.fromEmail` (and `port`, `fromName`) | The mail account the site sends from. Filled in: the account the site has always used. The password is in the `env` field of both 1Password items. |
| `production.turnstileSiteKey`, `staging.turnstileSiteKey` | The captcha's public key, one per name. **Not set yet.** |
| `production.emailAllowlist` | The addresses production may mail until it is opened. **Not set yet.** |
| `staging.emailAllowlist` | The addresses staging may mail, always. **Not set yet.** |

## Promote production

Production and staging are built from two flake inputs that name the same branch
(`flake.nix`). Staging follows the branch; production stays on the revision you pinned.
To release what staging runs:

1. Look at staging. Test it (Mollie test payments, the pages, the e-mails to the allow-list).
2. Copy staging's revision into production's pin:
   ```sh
   rev=$(jq -r '.nodes["orakel-staging"].locked.rev' flake.lock)
   nix flake lock --override-input orakel \
     "git+ssh://git@github.com/vanWaaijProductions/orakel-theater?ref=rewrite&rev=$rev&submodules=1"
   git diff --stat flake.lock       # only the orakel node (and its own inputs) changed
   ```
   `nix flake update orakel-staging` moves staging to the branch's newest commit first, if
   it should run something newer. `nix flake update orakel` moves production to the branch's
   newest commit instead (do not, unless that is what you tested).
3. Take a snapshot on purpose, so the way back is fresh:
   `sudo systemctl start orakel-backup` on themis.
4. Commit the lock, merge, promote `unstable` to `stable`, apply through Lodestar
   (`docs/lodestar.md`).
5. Watch: `journalctl -u orakel-backend -f`, then `https://hetorakeltheater.nl/api/health`.

The module and the packages of production come from the same input, so a new revision
changes both together.

## Rolling back

A release is a lock change, so the first way back is the commit before it.

| Situation | What to do |
|---|---|
| The new program misbehaves, the data is fine | Revert the lock commit, promote, apply. Or boot the previous generation from GRUB on the console, or `sudo nixos-rebuild switch --rollback` on the host until the next apply. |
| The new program changed the database and the old one refuses it | Revert the lock first (the old program), then put the last snapshot from **before** the release back with `orakel-restore` (`docs/orakel-restore.md`, "From the hourly snapshots"). Everything typed after that snapshot is lost. |
| The old program is fine, only a setting is wrong | Fix the setting in this repo, promote, apply. |

Going back does not undo database changes by itself. That is why step 3 above takes a
snapshot first.

## Opening the site later

Until the owner opens the site, production runs closed: the scheduler is off and the
site mails only `production.emailAllowlist`. Opening it is one edit in the host file:

```nix
hosting.orakel.production.open = true;
```

It turns the scheduler on and drops the allow-list (the assertion that demands one stops
asking for it). Nothing else changes. Before you do this:

- The scheduler's first run can do real work: old reservations expire, reminder e-mails go
  out, and personal data past its retention is anonymised for good. Read the Orakel
  repository's cut-over runbook (`docs/plans/cutover-runbook.md`) first.
- The owner says yes.
- A fresh snapshot exists (`sudo systemctl start orakel-backup`).

## Where to look

```sh
systemctl status orakel-backend orakel-frontend traefik
journalctl -u orakel-backend -e                # the API
journalctl -u orakel-staging-backend -e
journalctl -u traefik -e                       # certificates, routing
sudo orakel-ctl help                           # what the program can do (admin user, ...)
systemctl list-timers 'orakel-backup*' 'restic-themis*'
```

Grafana shows the host like any other server. The monitor probes
`https://hetorakeltheater.nl/api/health` and `https://staging.hetorakeltheater.nl/api/health`
from outside, and a failing probe or a certificate near expiry raises the `public-site`
alert (`docs/monitoring.md`).

## What has not been seen working

Evaluation and the checks (`tests/hosting-orakel.nix`, `tests/themis-orakel.nix`,
`tests/traefik-forwarded.nix`) prove how the pieces are wired together. Not yet proven on
the real host: a certificate issued through Cloudflare, a real visitor's address arriving
at the backend, a payment from Mollie reaching staging's webhook. Check them once, after
the first apply.
