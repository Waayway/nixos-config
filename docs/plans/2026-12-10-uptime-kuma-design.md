# Uptime Kuma for the homelab: replacing Healthchecks.io

Read-only design. Repo citations are `origin/stable:<path>:<line>` in
`/var/lib/hermes/workspace/repos/nixos-config-orakel` unless marked otherwise (PR #31 =
`origin/feat/themis-orakel`). nixpkgs/Kuma claims carry the exact revision or source URL.
Unverifiable items are marked **UNVERIFIED**.

## TL;DR

Kuma runs on hestia (nixpkgs has the module, pinned and unstable, identical options) and a
small cross-watch Kuma runs on the monitor VM, both exposed as a Tailscale Service the same
way hestia's `whoami` route and the router's `grafana` route already are. There is **no**
usable Kuma API for the current major version (v2's JSON import/export was removed and the
one maintained Python wrapper tops out at Kuma 1.23) — monitors and the Discord webhook are
one-time manual setup in the UI, backed up as a SQLite file alongside hestia's existing
restic job. Push monitors take `GET/POST /api/push/<token>?status=up|down`, token is
server-generated only. Grafana cannot pick a webhook URL per alert state, so every
Prometheus-expression rule (host-down, disk-full, failed-unit, memory, truenas-pool,
lodestar's four rules) keeps firing in Grafana and reaches Kuma through a small translator
on the monitor VM; the watchdog and the two backup pings need no translator, they point
straight at a push URL. Three checks (route-down, public-site, mail-port) are candidates to
become native Kuma HTTP(s)/TCP monitors in step 2; mail's 993 TLS-expiry probe is the one
piece I'd keep on Grafana a while longer (Kuma's cert-expiry support for non-HTTP TLS
monitors is unconfirmed). PR #31's themis backup heartbeat and probes slot into the same
design regardless of merge order; themis-first is cheaper. Biggest open risk: two
Kuma instances that both live inside the owner's own infrastructure are not an external
dead-man's switch the way Healthchecks.io was — a correlated failure (tailnet partition,
Discord outage, a Kuma bug) pages nobody. 19 of 20 Healthchecks checks are already used
after PR #31, which is itself a reason to move soon.

## Decision table

| Area | Decision | Rationale (one line) |
|---|---|---|
| Where Kuma runs | hestia (primary) + monitor (cross-watch, small) | Owner decision; matches nixpkgs module (one instance per host) |
| Config management | One-time manual UI setup, documented in 1Password | No maintained API for Kuma 2.x; see §2 |
| Backup | SQLite `.backup` into hestia's existing restic job | Reuses `hosting.backup.sqlite`, no new infra |
| Grafana bridge | Small webhook→push translator on the monitor VM | Grafana can't vary the URL by alert state; see §4 |
| Watchdog & backup pings | Point straight at Kuma's push URL, no translator | They're pure heartbeats already (no firing/resolved) |
| TrueNAS alert | Through the translator | Push API has no body-keyword filtering Healthchecks has |
| Step 2 candidates | route-down, public-site, mail (TCP) → native Kuma monitors | Kuma can probe these itself |
| Step 2 caution | mail-tls (993, cert expiry) stays on Grafana for now | Kuma's cert-expiry support on non-HTTP TLS monitors unconfirmed |
| Exposure | Tailscale Service per Kuma (`svc:hestia-kuma`, `svc:kuma-monitor`), own login | Kuma has no OIDC; same pattern as hestia's other routes |
| Rollout | Parallel with Healthchecks via a second webhook receiver | `alerts.nix`'s `contactPoint` already returns a list |
| PR #31 order | Themis's changes first, Kuma work second | Avoids rewriting PR #31's alert/backup additions twice |

## 1. nixpkgs: `services.uptime-kuma`

Present and identical in shape at both pins in `flake.lock` (`origin/stable:flake.lock`,
node `nixpkgs_2` = pinned `nixos-26.05`, node `nixpkgs-unstable`):

| | Pinned (`nixos-26.05`) | `nixpkgs-unstable` |
|---|---|---|
| Commit | `8ce73368d1efd4d657e9064d29b144a52046b4e8` | `f13cc2263db2091fb4650f8029eb334455cbde33` |
| Module | `nixos/modules/services/monitoring/uptime-kuma.nix` | same path |
| Package version | 2.5.5 | 2.5.13 |
| Hardening | full systemd sandbox (below) | same, plus `ProcSubset = "pid"` |

Source: `raw.githubusercontent.com/NixOS/nixpkgs/<rev>/nixos/modules/services/monitoring/uptime-kuma.nix`
and `.../pkgs/by-name/up/uptime-kuma/package.nix` (fetched directly; module origin is
nixpkgs PR #189807, 2022, so it's long-established, not a recent addition).

Options: `services.uptime-kuma.enable` (doc string: *"this assumes a reverse proxy to be
set"* — matches putting it behind hestia's own Traefik), `.package`, `.appriseSupport` (not
needed, Discord is a native Kuma provider), `.settings` — a **freeform** `attrsOf str` that
becomes the unit's `environment` verbatim, so any upstream env var works without a nixpkgs
option for it. Defaults baked into the module: `DATA_DIR=/var/lib/uptime-kuma/`,
`HOST=127.0.0.1`, `PORT=3001`, `UPTIME_KUMA_DB_TYPE=sqlite`.

`StateDirectory = "uptime-kuma"` → `/var/lib/uptime-kuma/` is a **directory** (SQLite DB +
uploads, not one file), `DynamicUser = true`, and the hardening list matches the repo's own
standards for a small service (`ProtectSystem=strict`, `NoNewPrivileges`, capability set
empty, `RestrictAddressFamilies`, etc.) — nothing to add on top.

No multi-instance submodule (`services.uptime-kuma.instances.<name>` does not exist) — not a
problem here, since hestia and the monitor VM are two separate NixOS evaluations, each
getting its own single instance.

**UNVERIFIED, flag for later:** Kuma has a long history of needing
`UPTIME_KUMA_WS_ORIGIN_CHECK=bypass` when the browser's Origin header doesn't match what the
server expects behind a reverse proxy; I could not confirm from upstream source in this
session whether 2.5.x still needs it when fronted by a Tailscale Service the way `whoami`
already is on hestia (`origin/stable:modules/server/hosting/traefik.nix:453-466`). If the
login page or WebSocket breaks after first switch, this is the first thing to try — it's a
one-line `settings` addition, not a module change.

## 2. Declarative or not — and the honest cost of choosing Kuma

**No usable API for the pinned/unstable version.** Management is Socket.IO only,
"internal and unversioned" per Kuma's own wiki. v1's JSON export/import under
Settings → Backup was **removed in v2**; a maintainer rejected restoring it
("nobody will maintain it, the same way the previous backup system was unmaintained",
GitHub issue louislam/uptime-kuma#6045) — official guidance is to back up the data
directory instead. The one community Python wrapper that looked promising,
`lucasheld/uptime-kuma-api`, last released 1.2.1 in September 2023 and its own
`requirements.txt` pins it to Kuma 1.21.3–1.23.2 — two major versions behind the 2.5.x this
module installs. A fork claiming v2 support exists on PyPI but its maintenance depth is
**UNVERIFIED**. Building a `healthchecks-sync`-style script against Kuma's internal
Socket.IO protocol would mean re-implementing and maintaining a client against an API the
project itself says is not a contract — strictly more fragile than what it would replace.

**Recommendation:** one-time manual setup through the UI (monitors, the Discord
notification provider, the two status pages if wanted), each push token copied into a new
1Password item the moment it's created (the token field is read-only with a copy button in
the UI — **not settable**, confirmed from `server/routers/api-router.js` and secondary
wrapper-library issues; there is no API path to create a push monitor with a chosen token).
This is the same shape the repo already uses for `healthchecks-hestia-backup`
(`origin/stable:modules/server/hosting/backup.nix:161-171`) — a URL in 1Password that a
script reads — just populated by hand once instead of by `healthchecks-sync` on every
switch.

**Failure mode — Kuma's database is lost:** everything (monitors, tokens, notification
config, status pages, history) is the one SQLite file,
`/var/lib/uptime-kuma/kuma.db`, under WAL while the service runs. Add it to hestia's
*existing* restic job the way the temporary Orakel SQLite database already is
(`origin/stable:hosts/servers/hestia.nix:117-118`, using the module's `sqlite`/
`sqliteAsOwner` options — `origin/stable:modules/server/hosting/backup.nix:220-240` —
which already run `sqlite3 ... .backup` as the file's owner, exactly what a WAL database
behind `DynamicUser` needs). Add `/var/lib/uptime-kuma/upload` (Kuma's upload subfolder,
path **UNVERIFIED** against the pinned module's layout — check after first run) to
`hosting.backup.extraPaths` the same way Odoo's filestore rides along after its dump
(`origin/stable:modules/server/backup/restic.nix:102-152`, ordering comment). No module
change needed — both options already exist and are generic. Restore is `restic-hestia
restore`, drop the stopped service's `kuma.db` back in place, and log in again; everything
else (push tokens, Discord webhook) restores with the file.

The monitor VM's small cross-watch Kuma is not proposed for backup: it holds exactly two
monitors and recreating them by hand takes minutes, and the monitor VM runs no restic today
(`backup.restic.homelab.enable` defaults to `config.truenas.enable`, which the monitor
doesn't set — `origin/stable:modules/server/backup/homelab.nix:13-18`). Adding restic there
just for two monitor rows is not worth the new infrastructure; document recreation steps
instead (§9).

**The one-paragraph honest cost, as asked:** Gatus would make every monitor, notification
provider and status page a value in this flake — diffed in review, reproduced from nothing
by `nixos-rebuild switch`, exactly the property `AGENTS.md` and `healthchecks-sync`'s own
existence already optimise this repo for everywhere else. Kuma gives that up: its state is
a SQLite database mutated through a browser session, with no supported export for the
version this module installs, so every monitor, every push token and the Discord provider
is a manual step that must be redone by hand after a disaster, is invisible to `git diff`,
and has to be retyped if Kuma is ever moved to a new host. The owner has already weighed
this against Kuma's UI and native push/Discord support and chosen Kuma; the honest trade is
that this is the one corner of monitoring that stops being "rebuild from the flake" from now
on.

## 3. Push monitor semantics

Source: Kuma's `server/routers/api-router.js` (`router.all("/api/push/:pushToken", ...)`)
plus issue discussion (louislam/uptime-kuma #922, #5639, #6586, #7264) — no single official
spec page was reachable, so the retry-countdown wording below is inferred from those
threads, not quoted from docs.

- **Every HTTP method is accepted**; the method is ignored. A `curl` with no `-X`, or
  Grafana's webhook POST, both work — no need to force GET.
- `status`: only the literal string `"down"` flips it down; **anything else, including a
  typo, is treated as up** (default is `"up"`). The translator (§4) must build this string
  exactly.
- `status=down` bypasses the retry/pending state entirely and goes straight to DOWN — good
  for "page now" semantics.
- `msg` (free text, default `"OK"`) and `ping` (0–100000000000, ms) are stored on the
  heartbeat and shown in the UI/notifications; map Grafana's `summary` into `msg`.
- Heartbeat Interval is how long Kuma waits for a push before it's "missed"; on a miss the
  monitor goes PENDING and rechecks every Retry Interval until Max Retries is exhausted,
  then DOWN — the same state machine as an active monitor, just driven by absence instead
  of a failed probe.
- Recovery: a single `status=up` push appears to flip it back up immediately (not
  consecutive successes) — but issue #6586 (open) says the internal retry counter doesn't
  reset on that recovery push, which can misaccount the *next* miss. Low severity, worth
  watching during the trial.
- Push-monitor down-notifications have a history of being reported unreliable across
  releases (#922, including a report against 2.0.2 in Jan 2026) — another reason to run the
  trial period (§8) before trusting it exclusively.

## 4. Grafana → Kuma bridge, rule by rule

Grafana's webhook contact point has one fixed URL per rule (`origin/stable:modules/server/
monitoring/alerts.nix:275-289`, `settings.url`); it cannot branch the target by
firing/resolved. Three shapes, picked per rule family:

1. **Pure heartbeat, no translator.** Watchdog and the two backup pings never need a
   firing/resolved distinction — "a request arrived" already means up. Point them straight
   at a Kuma push URL.
2. **Stateful, through a translator.** Every Prometheus-expression rule still fires/resolves
   in Grafana exactly as today; a small service on the monitor VM (where Grafana already
   runs) receives the existing webhook body (`{"status":"firing"|"resolved"}`,
   `origin/stable:modules/server/monitoring/alerts.nix:13-15`) and calls
   `/api/push/<token>?status=down` or `?status=up` on hestia's Kuma.
3. **Native Kuma monitor (step 2).** Where Kuma can probe the same thing itself.

| Rule (`alerts.nix` line) | Step 1 | Step 2 |
|---|---|---|
| `host-down` (41) | translator | stays — Prometheus-only signal |
| `vm-down` (47) | translator | stays — Proxmox exporter |
| `disk-full` (54) | translator | stays |
| `failed-unit` (61) | translator | stays |
| `route-down` (68) | translator | **move**: Kuma HTTP(s) monitor per route, same URLs blackbox already probes |
| `public-site` (77) | translator | **move**: Kuma HTTP(s) monitor, built-in cert-expiry notification covers both halves of this rule |
| `mail-port` (87) | translator | **split**: 25/587 move to Kuma "TCP Port" monitors; 993's cert-expiry half stays on Grafana (see caution below) |
| `truenas-pool` (99) | translator | stays — TrueNAS API via `truenas-pools.sh`, not a probe |
| `log-budget` (106) | translator | stays — internal Loki metric |
| `memory` (113) | translator | stays |
| `software-behind`/`updater-failed`/`upstream-stale`/`updater-stale`/`build-failed` (120-156) | translator | stay — Lodestar's own `lodestar_*` metrics, no Kuma equivalent |
| `watchdog` (157) | **direct push**, no translator | — |
| `hestia-backup` (168), `themis-backup` (PR #31) | **direct**, restic's own ping script edited to build the Kuma query string (§5) | — |
| `truenas` (180, Slack-type service) | **translator** (push API has no body-keyword filter; see §5) | unchanged |

**Caution on the `mail-port` split:** Kuma's monitor types include TCP Port and HTTP(s)
with cert-expiry, but I could not confirm from official docs whether a non-HTTP TLS
handshake monitor (what 993/implicit-TLS needs) carries the same certificate-expiry
notification HTTP(s) monitors get — **UNVERIFIED**. Until confirmed, keep `mail-tls`'s
cert-expiry half on Grafana/blackbox and move only the plain-TCP checks (25, 587) natively;
this is the one place I'd deviate from the brief's suggested "probes natively, step 2"
split and say so explicitly.

The translator itself: `pkgs.webhook` (adnanh/webhook) is present at both pins — confirmed
directly, `nix eval github:NixOS/nixpkgs/8ce73368d1efd4d657e9064d29b144a52046b4e8#webhook.version`
→ `"2.8.3"`, and the package exists (by name) at the unstable pin too. It matches a POST's
JSON fields against rules and runs a script with the match, no bespoke daemon code needed —
same spirit as this repo's existing `writeShellApplication` + `jq` scripts
(`origin/stable:modules/server/monitoring/healthchecks-sync.sh`). Two hooks:

```
POST /hooks/grafana/<slug>   body: {"status": "firing"|"resolved"}
  -> curl ".../api/push/<token-for-slug>?status=down"  (firing)
  -> curl ".../api/push/<token-for-slug>?status=up"     (resolved)

POST /hooks/truenas          body: Slack-shaped {"text": "..."}
  -> same failure/success keyword match alerts.nix already encodes (lines 183-192)
  -> curl ".../api/push/<truenas-token>?status=<down|up>&msg=<text>"
```

Grafana's contact points keep their existing `receivers` list shape
(`origin/stable:modules/server/monitoring/alerts.nix:275-289`) — add a second receiver
pointed at `http://127.0.0.1:<webhook-port>/hooks/grafana/<slug>` next to the existing
Healthchecks one. TrueNAS's Alert Services (Alerts → Alert Services) support more than one
service at a time, so add a second Slack-type service pointed at `/hooks/truenas` alongside
the existing Healthchecks one. Both are additive — nothing about today's path changes.

## 5. Restic and TrueNAS pings

**Restic.** `run`/`ping` in `origin/stable:modules/server/backup/restic.nix:67-221`: the
`healthchecks` option (`"full"|"failures"|"none"`, line 299-307) and
`healthchecksReference` (default `op://Homelab/healthchecks.io/url`, line 331-334) are
already a generic "ping URL" abstraction — the module doesn't know it's Healthchecks, it
just does `curl .../start` then `curl .../$code` (lines 87-89, 204-221). Generalising this to
Kuma without breaking anything mid-switch: keep the option names, change what the
1Password item at `healthchecksReference` / `op://Homelab/healthchecks-hestia-backup/url`
(`origin/stable:modules/server/hosting/backup.nix:161-171`) *contains* — swap the value from
a Healthchecks ping URL to `https://.../api/push/<token>` and adjust the two `curl` call
sites to append `?status=up`/`?status=down&msg=...` instead of Healthchecks' `/start` and
`/$code` path segments. This is a few lines in `restic.nix`'s `run`/`ping` functions, not a
new option, and it's the same edit for hestia's and (once it exists) themis's backup job —
one change in the shared module covers both.

**TrueNAS.** The alert service is Slack-type, posting a JSON body with a `text` field that
Healthchecks keyword-filters (`filter_http_body`/`failure_kw`/`success_kw`, encoded in
`origin/stable:modules/server/monitoring/alerts.nix:183-192` and sent by
`origin/stable:modules/server/monitoring/healthchecks-sync.sh:27-39`). Kuma's push endpoint
takes only query parameters (`status`, `msg`, `ping`) — confirmed in §3, no body-keyword
matching exists. **It needs the translator**: TrueNAS keeps posting to the same kind of
Slack-shaped webhook it already knows how to send, the `/hooks/truenas` hook on the monitor
VM (§4) does the keyword match and turns it into a push call. No change to TrueNAS's own
"Healthchecks homelab-truenas" alert service configuration pattern — just a new, second
service of the same Slack type pointed at the translator.

## 6. Exposure and security

Kuma has its own login (username/password, optional 2FA) and, confirmed from the long-open
tracking issue louislam/uptime-kuma#553 (opened 2021, still open as of a Oct 2025 PR that
remains unmerged, blocked on multi-user support work #6200): **no OIDC/SSO**, so it cannot
join Kanidm the way Grafana and Lodestar do
(`origin/stable:modules/server/monitoring/secrets.nix:44-49`,
`origin/stable:docs/lodestar.md`, "Public URL"). The workaround some deployments use —
reverse-proxy auth via oauth2-proxy with Kuma's own login disabled — exists as
infrastructure only on the *router* today (`origin/stable:modules/server/homelab/router/
gate.nix`); hestia's own Traefik has no equivalent forwardAuth gate. Building one just for
Kuma is new infrastructure for a monitoring dashboard; I'd skip it and rely on Kuma's own
login plus the tailnet boundary below as the two layers of defense, and revisit if Kuma ever
ships OIDC.

**Where the UI lives:** same mechanism hestia's `whoami` smoke test already uses —
`hosting.traefik.routes.kuma.backend = "http://127.0.0.1:3001"`
(`origin/stable:hosts/servers/hestia.nix:35`, `origin/stable:modules/server/hosting/
traefik.nix:453-466`) publishes a Tailscale Service `svc:hestia-kuma`, TLS-terminated by
Tailscale, reverse-proxied to Kuma's loopback listener. The monitor's small Kuma uses the
router's equivalent, `homelab.routes.kuma-monitor` the way Grafana does
(`origin/stable:modules/server/monitoring/grafana.nix:144-155`), firewalled to the router
only, same as Grafana's `grafanaClients` rule (same file, ~line 144).

**What must be reachable, and the grants that don't exist yet** (owner edits the Tailscale
policy via the API, `op://Homelab/tailscale-policy-authkey`,
`origin/stable:docs/lodestar.md`, "Tailscale policy"):

| Source | Destination | Port | Why | Precedent |
|---|---|---|---|---|
| `tag:hestia` | `tag:router` (new Service grant) | `svc:hestia-kuma` tcp:443 | hestia's own Kuma UI | `docs/lodestar.md` "hestia additions" — every new hestia route needs its own Service grant entry |
| `tag:monitor` | `svc:hestia-kuma` | tcp:443 | translator and watchdog push, and the cross-watch monitor | new; `tag:monitor`→`tag:hestia` on tcp:9100 already exists for node_exporter (`docs/hestia-odoo-mail-owner-tasks.md`), this is a second, separate grant |
| `tag:hestia` | `svc:kuma-monitor` | tcp:443 | hestia's Kuma watching the monitor's | new |
| `tag:themis` | `svc:hestia-kuma` | tcp:443 | themis's backup heartbeat (once themis runs Kuma-aware restic) | mirrors the hestia grant above |
| TrueNAS (LAN) | monitor VM, webhook port | tcp (local) | TrueNAS → translator | LAN firewall rule on the monitor module, **not** a Tailscale grant — TrueNAS already reaches the monitor on the LAN today for its Graphite exporter |

How tokens are stored: one new 1Password item per push monitor, vault Homelab, named
`healthchecks-*`'s replacement pattern — e.g. `kuma-hestia-backup`, `kuma-themis-backup`,
`kuma-watchdog`, `kuma-truenas`, one per bridged alert family — each with a `url` field
(`https://hestia-kuma.<tailnet>.ts.net/api/push/<token>`), read by opnix exactly like
`healthchecks-hestia-backup` is today. Readable by: whichever systemd units need them
(`services = [...]` in each `onepassword-secrets.secrets` entry, same pattern as
`origin/stable:modules/server/monitoring/secrets.nix:29-89`) — root for the restic/Grafana
EnvironmentFile cases, no broader than Healthchecks' keys are now.

## 7. Cross-watch design

Each side runs an Kuma **HTTP(s) monitor** against the other's status page or root URL (no
login needed — Kuma status pages are public by default) rather than a push, since neither
Kuma can push *to* the other on its own:

- monitor's Kuma → `https://hestia-kuma.<tailnet>.ts.net/` (or a dedicated public status
  page), interval short enough to notice within the brief's existing alert latency norms
  (the repo's own rules use 1–10 minute windows, `alerts.nix` `for` fields) — recommend 1
  minute interval, 2 retries, so a blip doesn't page and an outage pages within ~3 minutes.
- hestia's Kuma → `https://kuma-monitor.<tailnet>.ts.net/`, same interval/retries.
- Each notifies its own Discord webhook on down, independently — two separate paging paths,
  which is the point of the cross-watch.

**Honest failure cases:**

- **Both Kumas die at once** (a bug in a shared Kuma release both run, a correlated host
  failure, Discord itself down): nobody pages. Each side's alarm depends on the other being
  alive to notice and on Discord being reachable to say so. This is the design's one truly
  silent failure mode, and it's structurally different from what Healthchecks.io provided —
  see §10, ranked first.
- **The tailnet partitions** (hestia's Tailscale session drops, a grant is revoked, Hetzner
  blocks outbound): each side's cross-watch monitor goes down *locally* and pages through
  *its own* Discord webhook — this one is not silent, by design, as long as each Kuma can
  still reach Discord's API over the open internet independently of the tailnet (confirm
  this: Discord webhooks are plain HTTPS to discord.com, not tailnet-routed, so this holds).
- **What would close the remaining gap:** a watcher outside both Kuma instances and outside
  Discord — which is exactly what Healthchecks.io's role was. See §10.

## 8. Migration plan

Ordered; each step has an explicit rollback (undo the commit / flip the option back) because
nothing destructive happens until the "retire" step.

| # | Step | Files touched | Test | Effort |
|---|---|---|---|---|
| 1 | New module enabling `services.uptime-kuma` behind `homelab.monitoring.kuma.enable`, no exposure yet | new `modules/server/monitoring/kuma.nix` | `nix eval` the two hosts' `services.uptime-kuma.enable` (AGENTS.md "Verifying changes" pattern) | 1–2h |
| 2 | Wire hestia: enable + `hosting.traefik.routes.kuma`, extend `hosting.backup.sqlite`/`extraPaths` | `hosts/servers/hestia.nix` | same eval pattern + `nix flake check` | 1h (plus waiting on grant below) |
| 3 | Wire monitor's small Kuma + `homelab.routes.kuma-monitor`, firewalled to router | `hosts/servers/monitor.nix` or a small module next to `grafana.nix` | same | 1–2h |
| 4 | Owner: Tailscale grants (§6 table), Discord webhook, first-login on both Kumas, create every monitor + the push tokens, 1Password items | — (not a commit) | manual: `curl` each push URL once, confirm it shows in Kuma | 2–3h |
| 5 | Translator service (`pkgs.webhook` + hook scripts, §4) | new `modules/server/monitoring/kuma-bridge.nix` + 2 hook scripts | a VM test modelled on `origin/stable:tests/monitoring-vm.nix` (fake curl/webhook the way `tests/healthchecks-sync.sh` fakes `curl`) | 3–4h |
| 6 | Parallel run: add Kuma as a *second* receiver on every `contactPoint`, second TrueNAS Alert Service, restic pings both URLs | `modules/server/monitoring/alerts.nix`, `modules/server/backup/restic.nix` (ping only, `|| true` both calls) | `nix flake check`; watch both dashboards agree for the trial window | 2–3h |
| 7 | Trial period | — | owner compares Kuma vs Healthchecks for real alerts and the nightly backup pings | 1–2 weeks wall clock |
| 8 | Retire Healthchecks: drop its receiver from every `contactPoint`, delete the `healthchecks-sync` service block, `syncScript`/`syncJson`, `HC_CHANNELS` | `modules/server/monitoring/alerts.nix:35-38,208-213,275-289,304-377` | `nix flake check --no-build` | 1–2h |
| 9 | Delete the sync script and its test | `modules/server/monitoring/healthchecks-sync.sh`, `tests/healthchecks-sync.sh` | n/a (deleted) | <1h |
| 10 | Remove the now-unused secrets and Prometheus job for Healthchecks' own metrics | `modules/server/monitoring/secrets.nix:56-80`, `modules/server/monitoring/server.nix:80-99`, `modules/server/monitoring/exporters.nix:207-213,360-370`, `modules/server/monitoring/dashboards/overview.json:362` (the `hc_check_up` panel) | `tests/monitoring.nix` currently force-enables `homelab.monitoring.server.healthchecks` for its assertions (line ~29) — rewrite that test, don't just delete it | 2–3h |
| 11 | Step 2: move `route-down`/`public-site`/mail-TCP to native Kuma monitors, retire those three Grafana rules and their blackbox jobs | `modules/server/monitoring/alerts.nix` (drop 3 rule entries), `modules/server/monitoring/exporters.nix` (drop/shrink the `public`/`mail`/`blackbox` jobs) | `nix flake check`; manually confirm Kuma's cert-expiry notification actually fires (test cert, or wait for a real renewal window) | 3–5h, plus the mail-tls caution in §4 |
| 12 | `docs/monitoring.md` text update, drop Healthchecks mentions | `docs/monitoring.md` | prose review | <1h |

Total, excluding the trial-period wait: roughly 18–28 hours of change work, most of it in
steps 5 (the translator, genuinely new code) and 10–11 (unwinding things wired in six
different files).

**PR #31 interaction.** The PR (`origin/feat/themis-orakel`, diff against
`origin/stable...origin/feat/themis-orakel`) adds exactly the same shape hestia already
has: a `healthchecks-themis-backup` ping (`hosts/servers/themis.nix`, new `hosting.backup`
block; `modules/server/monitoring/alerts.nix`, new `themis-backup` check with no rule) and a
public probe pair for the two Orakel sites (`docs/monitoring.md` diff: `probePaths`
`/api/health` on both, picked up automatically by the existing `public` job, no new code).
Both land inside the pattern this design already generalises (§5's restic ping change, §4's
"stays bridged" `public-site` row) — whichever order the two land in, the other has to touch
the same handful of lines a second time:

- **Themis first (cheaper):** PR #31 merges against the current Healthchecks shape; the
  Kuma migration then touches `themis-backup`'s ping exactly the same way it touches
  `hestia-backup`'s (one shared edit in `restic.nix`, §5), and themis's two probe targets
  fall into the `public-site`→native-Kuma move in step 11 for free, since they're collected
  generically (`tools.publicSitesFrom`). No file is edited twice.
- **Kuma first:** PR #31 would need to be rebased past the `alerts.nix`/`restic.nix`/
  `secrets.nix` changes steps 6–10 make, re-deriving its `themis-backup` check against
  whatever `alerts.nix` looks like after retirement (possibly already deleted) — more
  rebase work for a branch that isn't about monitoring at all.

**Recommendation: let PR #31 land first**, then run this design against a repo where
`healthchecks-themis-backup` already exists and gets migrated together with `hestia-backup`
in the same restic-module edit.

## 9. Things the owner must do by hand

1. Create the new Discord webhook (not "Raika") in the Discord server/channel for homelab
   alerts; note its URL.
2. 1Password (vault Homelab): one item per Kuma installation for the webhook
   (`kuma-discord-webhook`, field matching opnix's expectations if it's ever read by a
   module — likely pasted straight into each Kuma's Settings > Notifications instead, no
   opnix item needed unless you want it reproducible across a Kuma reinstall) **and** one
   item per push monitor once created (see §6's naming: `kuma-hestia-backup`,
   `kuma-themis-backup`, `kuma-watchdog`, `kuma-truenas`, plus any per-alert-family items
   step 6 needs).
3. First Kuma admin user, on **both** instances (hestia's and the monitor's), at first
   boot — Kuma's setup wizard blocks until this exists.
4. Create every monitor by hand in each Kuma's UI (push monitors for the bridged alert
   families, the two cross-watch HTTP(s) monitors, and — step 2 — native HTTP(s)/TCP
   monitors for the probes that move) and copy each push token into 1Password as it's
   created (§9.2).
5. Tailscale policy edits (API, `tailscale-policy-authkey`): the five grants in §6's table,
   plus the `hestia-kuma`/`kuma-monitor` Service entries themselves (create, then
   `tailscale serve drain svc:X` + `advertise` on the advertising host, the same two-step
   dance `docs/homelab.md` finding 22 already documents for every new Service).
6. Confirm Kuma's upload-folder path under `/var/lib/uptime-kuma/` once it's running
   (§2's UNVERIFIED item), so the backup's `extraPaths` entry is right before the first
   restic run, not discovered at restore time.

## 10. Risks and open questions, ranked

1. **Two Kumas that both live inside the owner's own infrastructure are not an external
   dead-man's switch.** Healthchecks.io's stated job (per the brief) was to be "the external
   pager... off this homelab." A homelab-internal cross-watch between hestia and the monitor
   VM has no witness outside the owner's own tailnet/Discord/hosting accounts. **Open
   question for the owner:** keep exactly one Healthchecks.io check (there's headroom: 19 of
   20 used after PR #31, so one slot remains) purely as a last-resort dead-man's switch,
   pinged by something that isn't either Kuma? Whether Kuma itself can act as that pinger —
   i.e. whether "Healthchecks.io" is one of Kuma's 90+ notification providers, so a down
   event on either Kuma's cross-watch monitor could *also* notify a Healthchecks check as a
   backstop — is **UNVERIFIED** in this session and worth five minutes in Kuma's Settings >
   Notifications list before deciding.
2. **Push-monitor recovery/retry accounting bugs are open upstream** (#6586) and
   down-notification reliability for push monitors has a multi-year history of reports
   (#922) — exactly the mechanism §4/§5 leans on for backups and the watchdog. The trial
   period (step 7) is load-bearing, not optional, for this reason specifically.
3. **mail-tls cert-expiry parity with Kuma is unconfirmed** (§4) — shipping step 11 before
   checking this risks silently losing the one alert that watches Stalwart's certificate
   independent of the web sites' own ACME renewal.
4. **The translator is new, bespoke infrastructure** (§4/§8 step 5) in a repo whose whole
   monitoring story today is "Grafana rule → Healthchecks API, nothing else runs." It is the
   one piece of this design without a close existing precedent to copy, and its failure mode
   (translator down) silently drops every bridged alert from reaching Kuma while Grafana
   itself looks fine — worth its own small Grafana rule or Kuma monitor watching the
   translator's own health (not designed here; flagging the gap).
5. **Kuma's upload-folder path is unconfirmed** (§2, §9.6) — a wrong `extraPaths` entry
   means a Kuma restore comes back with every monitor and token (the DB) but any status-page
   custom image.
6. **Whether 26.05's `services.uptime-kuma` needs `UPTIME_KUMA_WS_ORIGIN_CHECK`** behind a
   Tailscale Service is unconfirmed (§1) — low effort to fix if wrong, but worth checking at
   first login rather than assuming.
7. **The owner has not picked the exact step-1/step-2 split** (brief's own framing) — this
   design proposes one (§4's table) and the mail-tls deviation; both are reversible by
   editing `alerts.nix` again, not a one-way decision.

## 11. Lead's review (added after reading the planner's output)

The planner built what the brief asked for: Grafana rules reaching Kuma through a translator. Reading it back, the translator is the weakest part, and I recommend dropping it. Two of the planner's own risks (§10 items 2 and 4) come from it.

**Simpler shape (recommended):**

- **Grafana alert rules** keep firing and resolving in Grafana as today, but the contact point is a native Grafana **Discord** receiver on the new webhook. Healthchecks only ever forwarded these to Discord, so the pager path stays one hop. No translator, no per-rule push tokens, no new service to watch.
- **The watchdog** pings a Kuma push monitor on hestia once a minute. If Grafana, Prometheus, the monitor VM or the network dies, Kuma on hestia pages. This keeps the dead-man's switch, which is the real job Healthchecks did.
- **Backup heartbeats** (`hestia-backup`, `themis-backup`) ping Kuma push monitors directly, as in §5.
- **TrueNAS alerts** post to the new Discord webhook through TrueNAS's Slack-type service: Discord accepts Slack-format payloads when the webhook URL ends in `/slack`. UNVERIFIED with TrueNAS's exact message format; test it once with "Send Test Alert". If it does not work, the translator comes back for this one hook only.
- **Step 2** (native probes for route-down, public-site, mail TCP) stays as the planner wrote it.

What this removes from §8: step 5 (the translator, 3–4 h plus its VM test), most of step 6, and the planner's risk 4. Roughly 18–28 h becomes roughly 12–20 h (my estimate from the planner's per-step numbers, not measured).

What it costs: a Grafana rule's state is no longer visible as a Kuma monitor, and the alert history lives in Grafana and Discord, not in Kuma. Kuma holds heartbeats, the watchdog, the cross-watch and the native probes.

**Open point both shapes share:** the cross-watch has no witness outside the owner's infrastructure (§10 item 1). One Healthchecks.io check kept only as a last-resort backstop, pinged by Kuma, would close it. The owner said they want to leave Healthchecks, so this stays an explicit decision.

**Claims taken from the planner and not re-checked by me:** the Kuma upstream issue numbers, "push token is not settable", "no usable API for 2.x" and the `webhook` package version. The nixpkgs module and version claims have commit hashes and are easy to re-check.
