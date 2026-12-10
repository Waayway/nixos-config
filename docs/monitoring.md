# Monitoring: Grafana, Prometheus, Loki, alerts

What watches the homelab, where it runs, and how to change it. Design:
`docs/plans/2026-10-22-monitoring-design.md`; plan and rollout:
`docs/plans/2026-10-22-monitoring-plan.md`. Live since 2026-10-23.

## What runs where

- **monitor** (VM 140, `10.0.10.140`, `hosts/servers/monitor.nix`, tag `tag:monitor`,
  Lodestar agent): Prometheus (`127.0.0.1:9090`, 90 days or 20 GB), Loki (`:3100`,
  one tenant per machine, 14 days), Grafana (`:3000`), and the exporters that watch
  machines without an agent. Prometheus and Loki keep their data on a second disk
  (`store-lvm`, label `monitor-data`, mounted at `/var/lib/monitoring`); it isn't backed
  up (history only, all config is in Nix). Without that disk Prometheus and Loki don't
  start (`RequiresMountsFor`) rather than filling the root disk.
- **Every NixOS server** (`modules/server/monitoring/agent.nix`, off on router-test):
  node_exporter (`:9100`, with the systemd collector) and Alloy shipping the journal to
  Loki (debug lines dropped, 1 h backfill after a restart). Docker hosts also run
  cAdvisor (`:9101`); the router exposes Traefik's metrics on `:8082`. These ports
  accept the monitor only (iptables rules from `homelab.monitoring.targets`, keyed on
  `homelab.monitoring.serverAddress`); the monitor reaches them, and Loki's own
  firewall accepts a host back, at `homelab.monitoring.address` (both default to the
  LAN address, `homelab.lan.address`).
- **hestia, over the tailnet** (owner decision 2026-11-30, option a): hestia is a
  Hetzner Cloud VM, not a Proxmox one, so it has no `homelab.lan.address` and
  `tools.monitoringTargetsFrom` would otherwise skip it entirely. Its host file sets
  `homelab.monitoring.address` to its own Tailscale IP (what the monitor scrapes and
  what Loki's firewall accepts) and `homelab.monitoring.serverAddress` to the monitor's
  Tailscale IP (what hestia's firewall accepts and what its Alloy pushes the journal
  to) - the same two options every host has, just pointed at tailnet addresses instead
  of LAN ones. Tailscale IPs are stable per node; a MagicDNS name is not usable here
  because the firewall rules are iptables `-s <address>` matches, not name lookups.
  This makes hestia a normal monitored host: Prometheus scrapes its node_exporter, it
  is a Loki tenant, and `disk-full`, `failed-unit`, `memory` and `log-budget` cover it
  like every other server - but only once the owner adds the two Tailscale grants in
  `docs/hestia-odoo-mail-owner-tasks.md` (`tag:monitor` to `tag:hestia` on 9100,
  `tag:hestia` to `tag:monitor` on 3100); until then the rules are rendered but nothing
  reaches hestia and nothing from hestia reaches the monitor.
- **themis, the same way:** a Hetzner Cloud VM with no LAN. Its host file sets
  `homelab.monitoring.address` (`100.107.212.67`, its own tailnet IP) and
  `homelab.monitoring.serverAddress` (`100.124.151.3`, the monitor's), and
  `homelab.monitoring.publicAddress` (its public IPv4, for the public probes). The grants
  are `tag:monitor` to `tag:themis` on tcp:9100 and `tag:themis` to `tag:monitor` on
  tcp:3100, owed by the owner (`docs/themis.md`, "Owner tasks"). Until then the rules are
  rendered and nothing passes.
- **On the monitor, for machines without an agent:**
  - Proxmox: prometheus-pve-exporter against `10.0.10.50:8006` as `monitoring@pve`
    (role `PVEAuditor`, token in 1Password `pve-monitoring-token`; certificate
    verification off, the API's certificate is self-signed).
  - TrueNAS: its Graphite exporter (Reporting → Exporters, `monitor`:
    `10.0.10.140:2003`, prefix and namespace `truenas`, every 10 s) into
    graphite_exporter; the names are mapped in
    `modules/server/monitoring/graphite-mapping.yaml` (everything else netdata sends is
    dropped). Pool health comes from `truenas-pools` (every 5 minutes,
    `midclt call pool.query` over SSH as `automation`).
  - Uptime: blackbox_exporter probes `https://<host>/` of every route in the flake
    (`homelab.routes` and the router's `extraRoutes`), so a new route is probed
    without editing anything here. A redirect to the sign-in page counts as up.
  - Public sites: the same exporter (job `public`) probes `https://<host><path>` for every
    `probePaths` entry of every `hosting.traefik.public.sites` site in the flake
    (`tools.publicSitesFrom`; hestia's Odoo portal, `docs/odoo.md`; themis's two Orakel
    sites, `https://hetorakeltheater.nl/api/health` and
    `https://staging.hetorakeltheater.nl/api/health`, `docs/orakel-hosting.md`) by their public
    name, and records the certificate's expiry (`probe_ssl_earliest_cert_expiry`). The
    mail site adds one entry of its own once a webmail is configured (slice E3b):
    `/webmail/`, expecting 200 - everything else on that host still answers 403 and is
    not probed, by design (`docs/mail.md`).
  - Public mail ports: the same exporter opens a TCP connection every 5 minutes to each
    port a host with `hosting.mail` binds to the internet - hestia's 25, 587 and 993.
    Which *hosts* get probed is still read from the flake (`hosting.mail.enable`), but
    the port numbers themselves are a hardcoded constant in `exporters.nix`, not read
    back from the module: Stalwart 1.x (slice E1) dropped `services.stalwart` entirely,
    so there is no longer a rendered `services.stalwart.settings` for anything to read
    those ports from - mail.nix's own listener ports are unexposed `let` constants now,
    same as the module's other internals. Two jobs, because one blackbox module cannot
    be both plain TCP and TLS: `mail` (module `tcp_connect`) for 25 and 587, `mail-tls`
    (module `tcp_tls`, which does the handshake and verifies the name) for the
    implicit-TLS listener, 993.
    That handshake is the only thing that watches the certificate Stalwart really serves,
    which a unit of its own exports from Traefik's ACME store (`docs/mail.md`) and which
    can therefore go stale while the web sites are fine.
    Port 25 is probed **by address** (`homelab.monitoring.publicAddress`, the one place
    this flake writes hestia's public IPv4 down) and the rest by name, so a DNS mistake
    does not read as a dead mail server; the records themselves are checked by
    `scripts/check-hestia-mail-dns.sh` (`docs/hestia-mail-dns.md`).
    Expect all three red until the DNS records and the first certificate exist, and
    check that the monitor's own uplink allows outbound 25 - many consumer connections
    do not, which would keep that one probe red for good.
  - Healthchecks.io's own metrics (`hc_check_up`) for the existing checks.

## Grafana

`https://grafana.vanwaaij.com`, tailnet only (Tailscale Service `grafana` on the
router). Normal visits go straight to Kanidm; members of `grafana-users` get in,
people with `admin = true` in `people.nix` as Admin, the rest as Viewer. Break-glass
when Kanidm is down: user `admin` at `/login?disableAutoLogin`, password in 1Password
`grafana-admin`.

Dashboards are files in `modules/server/monitoring/dashboards/` and read-only in the
UI; change them in git. **Homelab overview** is the home page (machines and routes
up/down over time, then graphs per area, per-machine detail in the collapsed rows at
the bottom); the others are vendored from grafana.com (Node Exporter Full 1860,
Proxmox 10347, Traefik 17346, cAdvisor 14282) plus a log explorer.

## Logs and the daily budget

Each machine is a Loki tenant. `homelab.monitoring.agent.logBudgetMB` (default 200)
is its budget per 24 h. Every 5 minutes `loki-budget` sums the bytes Loki *accepted*
per machine over the last 24 h; over budget, it gives that tenant a zero ingestion
rate in Loki's runtime config (no restart), and lifts it once the machine is below
90 % of its budget. While blocked, the machine's logs are dropped and the
`log-budget` alert is firing. Raise a budget in the host file
(`options.homelab.monitoring.agent.logBudgetMB = 400;`). The real daily ceiling is a
little above the budget (up to 5 minutes at 1 MB/s before the next check).

## Alerts

Grafana's alert rules (`modules/server/monitoring/alerts.nix`) each report to their
own Healthchecks.io check, `homelab-<rule>`: `host-down`, `vm-down` (VMs with
`onboot`), `disk-full` (> 85 %, also Proxmox storage), `failed-unit`, `route-down`,
`truenas-pool`, `log-budget`, `memory` (< 10 % free), `public-site` (a public site down
for 5 minutes, or its certificate expiring within 14 days) and `mail-port` (a public mail
port that does not accept connections for 10 minutes - longer than the others because the
certificate export restarts the mail server on renewal - or that certificate expiring
within 14 days). `route-down` covers the front-door routes only
(`probe_success{job="blackbox"}`), so one outage pages once. A firing notification marks the
check down, a resolved one marks it up (keyword filters on the request body). The
notification goes to the Discord integration **VWP BACKUP** only (`HC_CHANNELS` in
`alerts.nix`; the sync replaces a check's integrations with it, never "all": the
project also has the Raika Discord). Tested end to end on 2026-10-23: a failed unit
took the check down after ~6.5 minutes and back up 2 minutes after it was cleared. `healthchecks-sync` creates the checks through the API on every switch
(read-write key in 1Password `healthchecks-api-key`; the free plan allows 20 checks).

Three checks have **no rule** and are pinged by the thing they watch, because "it did not
run at all" is not a metric: `homelab-truenas` (below), `homelab-hestia-backup` and
`homelab-themis-backup`. The last two are pinged by the nightly `restic-hestia` and
`restic-themis` with `/start` and then their exit status and log (timeout a day plus two
hours each, ping URLs in 1Password `healthchecks-hestia-backup` and
`healthchecks-themis-backup`; `docs/hestia-restore.md`, `docs/orakel-restore.md`). That makes
**19 synced checks of the 20** the free plan allows - one is left, so think before adding
another.

- **One check per rule, grouped per host:** if two machines trip the same rule, the
  check turns green when the first recovers although the second is still bad, until
  the 4-hourly repeat. Look at Grafana's alert list when a check flaps.
- **Watchdog:** a rule that always fires pings `homelab-watchdog` every minute. If the
  monitor, Grafana, Prometheus or the network is down, the pings stop and Healthchecks
  alerts after 5 + 5 minutes.
- **When Healthchecks.io is unreachable** Grafana retries and the notifications are
  late; nothing is lost on the monitor's side.
- **TrueNAS's own alerts** (SMART, pool, updates) go to `homelab-truenas` through a
  TrueNAS alert service of type Slack (Alerts → Alert Services, "Healthchecks
  homelab-truenas"), posting to the check's ping URL (not `/fail`). The check filters
  on TrueNAS' message text (`alerts.nix`): a message with a new alert or a "Current
  alerts" list marks it down, one that only clears alerts marks it up, so it recovers on
  its own once TrueNAS has no alerts left at the service's level (WARNING). TrueNAS'
  "Send Test Alert" is ignored. A *dismissed* alert sends no "cleared" message: then
  mark the check up by hand (`curl -d 'been cleared'
  https://hc-ping.com/<ping key>/homelab-truenas`, the ping key is in 1Password
  `healthchecks-ping-key`; a body without a keyword is ignored).

## Uptime Kuma

Two small instances (`homelab.monitoring.kuma.enable`,
`modules/server/monitoring/kuma.nix`, `services.uptime-kuma` from nixpkgs), each with its
own login - Kuma has no OIDC. **hestia** runs the primary one; **the monitor** runs a
second, small one whose only job is to watch hestia's and be watched back, so each side
pages through its own Discord webhook independently if the other goes quiet.

- **hestia's UI**: `https://hestia-kuma.tail41ca60.ts.net/` (Tailscale Service
  `svc:hestia-kuma`, `hosting.traefik.routes.kuma.backend` - the same mechanism as the
  `whoami` smoke test on the same host).
- **The monitor's UI**: `https://kuma-monitor.vanwaaij.com` (the router's
  `homelab.routes.kuma-monitor`, the same mechanism as Grafana's route), its backend
  firewalled to the router's own address only.
- **Monitors are created by hand**, in each instance's own UI: Kuma 2.x has no usable
  management API (v1's JSON import/export was removed in v2), so nothing in this repo
  creates a monitor, the Discord notification provider, or either instance's first admin
  user - see `docs/uptime-kuma.md` for the checklist.
- **Backup and restore**: hestia's database (`/var/lib/uptime-kuma/kuma.db`, SQLite under
  WAL) and its upload folder ride along in hestia's existing restic job
  (`hosting.backup.sqlite.kuma`, `hosting.backup.extraPaths`,
  `hosts/servers/hestia.nix`) - copied out with `sqlite3 .backup` as the file's own
  owner before each run, the same way the temporary Orakel database is. Restore: stop
  `uptime-kuma.service`, put the restored `kuma.db` (and `upload/`) back under
  `/var/lib/uptime-kuma/`, start it again and log in - every monitor, push token and the
  Discord provider come back with the file. The monitor's small instance is not backed
  up (two monitors, minutes to recreate by hand) and runs no restic today.

## Adding something

- **A new NixOS server** is monitored by being a server (`type = "server"`): it gets
  the agent, and the monitor scrapes it once both are applied. A server with no LAN
  (not a Proxmox VM, like hestia and themis) sets `homelab.monitoring.address` and
  `homelab.monitoring.serverAddress` to Tailscale IPs instead of leaving them at their
  LAN defaults, plus the matching Tailscale grants (see hestia's entry above).
- **A new exporter on a server:** run it, open nothing yourself, and declare
  `homelab.monitoring.targets.<name> = { port = …; };` in its module; the firewall
  rule and the Prometheus job (named `<name>`) follow.
- **A new route** is probed automatically, and so is a new public site
  (`hosting.traefik.public.sites.<name>.probePaths`) and a new public mail port
  (a listener in `hosting.mail` that is not on loopback).

## Secrets (1Password, vault Homelab)

`grafana-admin` (`password`, `secret-key`), `kanidm-oauth2-grafana`,
`pve-monitoring-token` (`env`), `healthchecks-ping-key` (`env`, `HC_PING_KEY=…`),
`healthchecks-api-key` (`credential` read-write; the source fields `ping_key`,
`read_only`, `project_uuid` live here too), `healthchecks-readonly-key`,
`healthchecks-project` (`uuid`), `truenas-automation`. Units that read them start after
`opnix-secrets` (`modules/server/monitoring/secrets.nix`).

## Rebuilding the monitor

It applies through Lodestar like the other servers (4 GB is enough to evaluate the
flake). Starting over: clone template 9000 to VM 140 (2 vCPU, 4 GB, 16 GB root on
`store-lvm`, `cpu: host`, `onboot`), add a 64 GB `store-lvm` disk and format it
`mkfs.ext4 -L monitor-data`, place the opnix token (`/etc/opnix-token`), switch to
`#monitor`, reboot, clone `stable` into `~monitor/.flake`. History starts empty.
