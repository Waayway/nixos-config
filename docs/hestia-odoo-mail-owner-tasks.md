# Owner tasks: Odoo, mail and Peppol on hestia

Things only the owner can do, as a checklist. Tailscale policy, DNS, Hetzner and
1Password are the owner's; the agent writes the task here and carries on. Later
slices append to this file.

## Before `feat/hestia-odoo-mail` is promoted to `stable` and applied to hestia

- [ ] **1Password item `odoo-admin`, field `password`** (a long generated string).
      Without it `opnix-secrets` fails and `odoo.service` refuses to start, by
      design: `docs/hestia-odoo-mail-secrets.md`.
- [ ] **`tag:hestia` in the Tailscale policy's `tagOwners`, owned by `tag:nixos`.**
      Without it hestia cannot (re)join the tailnet with its tag, and opnix's trust
      credential is `tag:nixos` (`AGENTS.md`, Gotchas). This is already true today
      and is not caused by Odoo, but it blocks an apply.
- [ ] **Tailscale grant `tag:hestia` to `svc:id` on tcp:443**, as `tag:prod` has
      (`docs/identity.md` step 5). Odoo talks to Kanidm server to server (token and
      JWKS), so without it the Kanidm login fails - the rest of Odoo works.
- [ ] **Make `id.vanwaaij.com` resolve to the Kanidm Service from hestia** - see
      "Proposal: how hestia reaches Kanidm" below, which needs a decision first.
- [ ] **Cloudflare A record `odoo.vanwaaijproductions.com` to hestia's public IPv4**
      (DNS-only, never proxied: Traefik answers the ACME HTTP-01 challenge on port
      80 itself). Until it exists, Traefik retries the certificate and the site
      serves no valid TLS; nothing else on hestia is affected.
- [ ] Check hestia's Hetzner firewall (if any) lets 80 and 443 in. The NixOS
      firewall opens them with `hosting.traefik.public.enable`.

## After the first apply to hestia

- [ ] Apply to **identity** (VM 111) as well, so Kanidm provisioning creates the
      `odoo` client and the `odoo-users` group.
- [ ] `scripts/kanidm-oauth2-secret.sh odoo` → 1Password item `kanidm-oauth2-odoo`,
      field `credential`.
- [ ] Enter the provider in Odoo once (the exact values, the first-login bootstrap
      and how to switch password login off afterwards: `docs/odoo.md`).
- [ ] Measure what Odoo really uses (`systemctl status odoo`,
      `systemd-cgtop -m`, `ps -o pid,vsz,rss -C odoo`) and feed the numbers back into
      `hosting.odoo.memoryMax` and the `limit_memory_*` of
      `modules/server/hosting/odoo.nix` (their comment says they are an estimate).
      This is also the input for the decision whether orakel can share this host
      (design, section 3.7).

## Mail (slice B1): before the branch is promoted

- [ ] **1Password items `stalwart-admin`, `stalwart-account-catchall`,
      `stalwart-account-bounce`, `stalwart-account-odoo`, `stalwart-account-thijs`,
      `stalwart-account-noreply`**, each with a `password`
      field (`docs/hestia-odoo-mail-secrets.md`). Without any one of them
      `opnix-secrets` fails and `stalwart.service` refuses to start, by design.
- [ ] **Cloudflare A record `mail.vanwaaijproductions.com` to hestia's public IPv4**
      (DNS-only, never proxied), plus AAAA if hestia's IPv6 address is to be used.
      It does double duty: it is how mail reaches the host, and it is what lets
      Traefik obtain the certificate that Stalwart then serves on 587 and 993.
      Until it exists, Stalwart runs **without a certificate**: port 25 still takes
      mail in the clear, but submission refuses password authentication and IMAPS
      fails the handshake.
- [ ] **rDNS (PTR) for hestia's IPv4 (and IPv6) set to `mail.vanwaaijproductions.com`**
      in the Hetzner console. Without a matching PTR, Gmail and Outlook reject or
      spam-file everything this host sends, whatever SPF and DKIM say.
- [x] **Q16, the outgoing relay (resolved 2026-12-02): no relay, for now.** Hetzner
      lifted the outbound port 25 limit on hestia (checked from the host itself: a real
      220 banner from `gmail-smtp-in.l.google.com:25`); `hosting.mail.relay` stays
      `null` and `hosting.mail.outbound25Open = true` in `hosts/servers/hestia.nix`, so
      Stalwart delivers directly. `relay` stays in the module as a config fallback
      (`docs/mail.md`, "The relay and `outbound25Open`") - if Gmail or Outlook later
      junk mail from this host's own IP, set it and create `stalwart-relay`.
- [x] **File the Hetzner port 25 limit request** once the account is old enough and
      has a paid invoice (about 2026-12-11 by the design's reckoning, and the limit
      is per account - see Q17). That is what eventually replaces the relay.
- [x] **Q14, the mailbox list (answered 2026-11-30):** `thijs@` (the owner's own
      mailbox) and `noreply@` (the submission login for the owner's web apps; send
      only, nobody reads it), next to the three Odoo needs. Nobody can read mail in a
      client until a webmail or mail client is chosen (Q18): `thijs` can already sign
      in over IMAP on 993.
- [ ] Check hestia's Hetzner firewall (if any) lets **25, 587 and 993** in. The
      NixOS firewall opens exactly those three.

## Mail (slice B1): after the first apply

- [ ] **Expect the unit to restart itself two to four times in the first few seconds.**
      Stalwart 1.x's own `stalwart.service` deliberately fails its first one or two
      starts on a from-scratch deploy (leaving "bootstrap mode", then replacing the
      server's own default listener set) before settling - this is by design, not a
      problem; `docs/mail.md`, "How the unit starts" has the exact sequence and what
      the journal shows for it. It resolves in single-digit seconds, well inside the
      unit's own restart budget. It should **not** trip any monitoring alert: a unit
      cycling through `Restart=on-failure` never actually reaches systemd's `failed`
      state (checked directly - `node_systemd_unit_state{state="failed"}` stays at 0
      throughout an on-failure auto-restart loop; only `StartLimitBurst` being
      exhausted would make that happen), and hestia is not even wired into the
      monitor's `failed-unit` rule yet regardless (see "Monitoring" below) - so there is
      nothing to silence here, only something to recognise if seen in the log.
- [ ] **Publish the DKIM record.** The host generates the key itself at the first
      start; read the record's value on hestia with
      `sudo scripts/stalwart-dkim-record.sh` (Stalwart 1.x has no DNS-record file to
      `cat` any more) and add it to Cloudflare as a TXT record on
      `mail._domainkey.vanwaaijproductions.com`.
- [ ] The rest of the DNS records (MX, SPF, DMARC, MTA-STS, TLS-RPT, autoconfig) are
      slice B2's job: it generates the exact list.
- [ ] **Enter the mail settings in Odoo once** (outgoing server, alias domain,
      the two incoming servers): `docs/mail.md`, "How Odoo is wired".
- [ ] **Measure Stalwart's memory** (`systemctl status stalwart`, or better,
      `anon`+`shmem` from `cat /sys/fs/cgroup/system.slice/stalwart.service/memory.stat`
      - `MemoryCurrent`/`MemoryPeak` also count reclaimable file cache and read high
      even when Stalwart itself is fine) and replace the estimate in
      `hosting.mail.memoryHigh` (256M, set in slice E3b from a live anon+shmem
      measurement of ~113 MiB with both Applications mounted) - still not measured
      against a real mailbox in actual use.
- [x] **Decide the webmail** (Q18, decided 2026-12-01/02): **Bulwark Lite**, served by
      Stalwart itself as an `Application` at `/webmail` - not Roundcube. Implemented in
      slice E3b; reachable at `https://mail.vanwaaijproductions.com/webmail` once the
      `mail` DNS record and the certificate exist (both already required for mail
      itself - nothing new to add to DNS for this). `docs/mail.md`'s "Webmail" section
      has the full picture, including what it cannot do (no SSO, no push, no settings
      sync; AGPL-3.0-only).
- [ ] **Register an `OAuthClient` for Bulwark** (`bulwark-webmail`, public, no secret,
      redirect URI `https://mail.vanwaaijproductions.com/webmail/`) if the first real
      sign-in from a browser does not work on its own - not exercised by any VM test
      (no browser), and whether Stalwart 1.x auto-registers an unknown client id on
      first use is **[unverified]** here. `docs/mail.md`'s "Webmail" section has the
      exact field values.
- [ ] **Approve the Bulwark Lite release pin whenever it is bumped**
      (`hosting.mail.bulwark.{version,hash}`, `modules/server/hosting/mail.nix`):
      the sha256 the module carries, checked against the tag's own `.sha256` file and a
      fresh download - Stalwart itself checks neither when it reads the `file://`
      resource. Current pin: 1.22.1.

## DNS (slice B2.1): the records, in `docs/hestia-mail-dns.md`

That document holds the exact values, ready to copy, with the reasoning and the order to
add them in. The checklist here is only the list of actions; check the result with
`scripts/check-hestia-mail-dns.sh` (it needs nothing but `dig` and runs from anywhere).

- [ ] **Watch out for the wildcard.** The zone already has
      `*.vanwaaijproductions.com CNAME server.vanwaaijproductions.com`
      (→ `46.225.24.182`, measured 2026-11-30), so `mail`, `odoo`, `webmail`, `mta-sts`
      and `_dmarc` all resolve to the **wrong** machine today. An explicit record takes
      the name back; nothing has to be deleted.
- [ ] **A `mail` → `157.90.114.18`** and **A `odoo` → `157.90.114.18`**, both DNS only
      (grey cloud). Already listed above under slice A and B1; the point here is that
      they are **A records, not CNAMEs**, and that there is **no AAAA** (hestia has no
      public IPv6; an AAAA would make Gmail time out).
- [ ] **MX `@` → `10 mail.vanwaaijproductions.com`**. One MX, no backup MX.
- [ ] **TXT `@` → the SPF record.** Which of the two forms depends on Q16: with a relay
      the provider's `include:` has to be in it, without one it is
      `v=spf1 ip4:157.90.114.18 -all`. The domain may publish exactly one SPF record,
      and it has none today.
- [ ] **TXT `mail._domainkey`** = the line printed by `scripts/stalwart-dkim-record.sh` on
      hestia (about 400 characters; paste it whole, Cloudflare splits it). Only possible
      **after** the first apply, because the host generates the key then.
- [ ] **TXT `_dmarc` → `v=DMARC1; p=none; rua=mailto:thijs@vanwaaijproductions.com; fo=1`**, and
      then the upgrade path in `docs/hestia-mail-dns.md`: two clean weeks → `quarantine`,
      two to four more → `reject`.
- [ ] **PTR for `157.90.114.18` → `mail.vanwaaijproductions.com`** in the Hetzner
      console. Today it is `static.18.114.90.157.clients.your-server.de`.
- [ ] Optional, any time: **TXT `_smtp._tls` → `v=TLSRPTv1; rua=mailto:thijs@vanwaaijproductions.com`**.
- [x] **File the Hetzner port 25 request** - the text to send is at the bottom of
      `docs/hestia-mail-dns.md`. Both machines in this zone are Hetzner
      (`*.clients.your-server.de`), so if hestia shares that account the one-month age
      requirement is probably already met (Q17).
- [ ] Not now: MTA-STS and autoconfig/autodiscover both need an HTTPS host serving a
      static file, which hestia has no module for. The smallest design for both is in
      `docs/hestia-mail-dns.md`, "Later".

## Backups (slice B2.2): the Storage Box sub-account

The module is written and checked but **switched off** in `hosts/servers/hestia.nix`
(two commented lines next to the other options), because it refuses to be enabled
without a Storage Box to write to. Everything it does and how to restore from it:
`docs/hestia-restore.md`.

- [x] **Create a Hetzner Storage Box sub-account for hestia** (Hetzner Robot → the
      Storage Box → Sub-accounts → new, with its own password and SSH key, home
      directory of its own, SSH/SFTP enabled). **Not** the homelab's `u592252-sub2`:
      hestia is internet-facing, and a key that can write to the homelab's repository
      can also delete from it. That separation is the whole reason this is a module of
      its own.
- [x] **Read the new sub-account's SSH host key** and put it in the host file:
      `ssh-keyscan -p 23 -t ed25519 <uXXXXXX-subN>.your-storagebox.de`, checked against
      the fingerprint Hetzner shows. It is a public key, so it belongs in the repo.
- [ ] **1Password items `storagebox-hestia` (`private key`), `restic-hestia`
      (`password`) and `healthchecks-hestia-backup` (`url`)** -
      `docs/hestia-odoo-mail-secrets.md`. Keep the `restic-hestia` password somewhere a
      human can reach **without a working computer**: a restore needs it before
      anything else works, and nothing can open the repository without it.
- [x] **Uncomment the two lines in `hosts/servers/hestia.nix`** and fill in user, host
      and host key. Nothing else is needed; the dumps follow what the host runs.
- [ ] **After the first run:** `sudo systemctl start restic-hestia`,
      `journalctl -u restic-hestia -e`, then `sudo restic-hestia snapshots`, and confirm
      the Healthchecks check `homelab-hestia-backup` went green.
- [ ] **Rehearse one restore** (`docs/hestia-restore.md`, "Rehearse a restore"). A
      backup nobody has restored is a hope, not a backup. Do it once after the first
      real run, and again after an Odoo or PostgreSQL upgrade. **Never start Odoo on a
      restored copy without neutralising it first**: it would send the mail in its queue
      and can take the Peppol registration over from the live database (design §6).

## Monitoring (slice B2.3): the public probes

The probes themselves need nothing from you - the monitor picks up hestia's public site
and mail ports from the flake (`docs/monitoring.md`). These three do.

- [ ] **Check the monitor's uplink allows outbound 25.** Many consumer connections block
      it, and then the `mail` probe for `157.90.114.18:25` stays red for good while the
      port is fine. From the monitor: `nc -vz 157.90.114.18 25`. If it is blocked, say so
      and the port 25 target comes out again (the 587 and 993 probes are unaffected).
- [ ] **Healthchecks.io is now at 18 checks of the 20** the free plan allows (16 alert
      rules plus `homelab-truenas` and `homelab-hestia-backup`, which ping themselves).
      The next two checks are the last two; after that the plan has to grow or a check
      has to go.
- [ ] **Decide what should watch hestia itself** (not just from outside). hestia runs the
      monitoring agent (`node_exporter` and Alloy) but has no `homelab.lan.address`, so
      `tools.monitoringTargetsFrom` skips it: the monitor scrapes no metrics from it, it
      is not a Loki tenant, and its Alloy pushes the journal at `10.0.10.140:3100`, a home
      LAN address a Hetzner machine cannot reach. So `disk-full`, `failed-unit`, `memory`
      and `log-budget` do **not** cover hestia today - only the new external probes and
      the backup's own check do. Three ways out, smallest first:
      1. accept it, and turn the agent off on hestia (one line) so Alloy stops retrying
         into a black hole on a 3.8 GB machine;
      2. point hestia's `homelab.monitoring.serverAddress` at the monitor over the
         tailnet and give the monitor a scrape target for hestia the same way (needs a
         Tailscale grant from the monitor to hestia on tcp:9100, and a tailnet address
         for hestia in the flake - policy, so yours);
      3. leave the agent on and only ship logs, once (2)'s address exists.
      Nothing in this branch does any of this: it needs a Tailscale policy change and an
      address that is yours to hand out.

## Proposal: how hestia reaches Kanidm (needs a decision)

Today `id.vanwaaij.com` resolves to the home WAN address from hestia and a
connection times out (design, section 3.6). The working path for a tailnet client is
the router's CoreDNS, which answers each published route's host with its Tailscale
Service address (`modules/server/homelab/router/dns.nix`); the LAN gets the same
through UniFi, and the router's Traefik serves `id.vanwaaij.com` with the
`vanwaaij.com` wildcard certificate, so the name validates over the tailnet
(`docs/identity.md`, "Known limits").

Preferred (owner-side, no change in this repo): in the Tailscale admin console, add
the router's CoreDNS as a **split-DNS nameserver restricted to the search domain
`vanwaaij.com`**. Every tailnet node, hestia included, then resolves
`*.vanwaaij.com` through the router and everything else through its own resolver
(Hetzner's for hestia), which keeps a public-facing host from depending on the home
connection for all of its DNS. Verify on hestia afterwards:

```sh
tailscale dns status
getent hosts id.vanwaaij.com          # expect a 100.x address
curl -sf https://id.vanwaaij.com/status
```

Alternative if a global tailnet nameserver is not wanted: a per-host entry on hestia
(`services.resolved` routing `~vanwaaij.com` to 100.100.100.100, or a
`networking.hosts` line). Not proposed, because a pinned Service address drifts and
it only fixes one host.

Not touched by slice A either way: no networking change outside the Odoo module.

## Monitoring hestia over the tailnet (slice C2)

hestia now has `homelab.monitoring.address` (its own Tailscale IP, `100.122.177.35`)
and `homelab.monitoring.serverAddress` (the monitor's Tailscale IP, `100.124.151.3`)
set in its host file, in place of the LAN addresses every other server uses (hestia
has none - Hetzner Cloud, not a Proxmox VM: `docs/monitoring.md`). Both are stable
per-node Tailscale IPs (`tailscale status`, 2026-11-30); a MagicDNS name would not
work here because the firewall rules key on addresses. The repo side is done - the
firewall rules, the Prometheus scrape target, the Loki tenant and the alert coverage
(`disk-full`, `failed-unit`, `memory`, `log-budget`) all follow from that one pair of
values - but nothing reaches hestia and nothing from hestia reaches the monitor until
these two grants exist. The monitor's own host is already `tag:monitor`
(`hosts/servers/monitor.nix`); there is nothing to add there.

- [ ] **Tailscale grant `tag:monitor` → `tag:hestia` on tcp:9100** (node_exporter; add
      tcp:9101 too if hestia ever runs Docker/cAdvisor, which it does not today).
      Without it, Prometheus's scrape of `100.122.177.35:9100` times out and
      `host-down` never clears for hestia.
- [ ] **Tailscale grant `tag:hestia` → `tag:monitor` on tcp:3100** (Loki). Without it,
      hestia's Alloy cannot push the journal to `100.124.151.3:3100`; its logs queue
      in Alloy's own backlog and then drop, so `log-budget` and `failed-unit` never
      see hestia's logs either.

The repo's other policy additions are described in prose (`docs/lodestar.md`,
"Tailscale policy"), not as literal JSON, so here is both: the two lines to paste into
the policy's `grants` array (API, 1Password item `tailscale-policy-authkey`), and the
same as a table.

```json
{ "src": ["tag:monitor"], "dst": ["tag:hestia"], "ip": ["tcp:9100"] },
{ "src": ["tag:hestia"], "dst": ["tag:monitor"], "ip": ["tcp:3100"] }
```

| Source | Destination | Protocol/port | What it allows |
|---|---|---|---|
| `tag:monitor` | `tag:hestia` | tcp:9100 | the monitor scrapes hestia's node_exporter |
| `tag:hestia` | `tag:monitor` | tcp:3100 | hestia's Alloy pushes its journal to Loki |

After both exist, nothing on either host needs reapplying (these are firewall rules
already rendered on both sides): from the monitor, `curl http://100.122.177.35:9100/metrics`
should answer, and `journalctl -u alloy -e` on hestia should stop retrying.
