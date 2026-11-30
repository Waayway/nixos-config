# Odoo Community + mail server + Peppol on hestia

Status: DRAFT v0.3. Built on a local branch, proven in VMs, NOT applied to
hestia. Written 2026-11-30. Repo: nixos-config. Builds on
`2026-11-10-lodestar-hosting-platform-design.md` (hestia, its Traefik,
Lodestar). Older versions are kept outside the repo.

Changes since v0.2: the branch `feat/hestia-odoo-mail` now holds the Odoo,
mail, backup and monitoring modules (section 1b); Roundcube is dropped (the
owner picks the webmail); mail data lives in PostgreSQL; findings from the VM
tests (relay CA, wildcard DNS, hestia is not monitored, an insecure Python
library); owner task list and open questions updated.

## 1. Goal

Cancel the Odoo Online subscription (ends **2027-01-17**). Run Odoo
Community on `hestia` at `odoo.vanwaaijproductions.com` (public, with the
customer portal). Run Stalwart mail for `vanwaaijproductions.com` on hestia,
wired into Odoo, with a webmail the owner still has to choose. Keep Peppol (`0106:95570411`) working.
Sign-in to Odoo through Kanidm.

## 1b. Build status (branch `feat/hestia-odoo-mail`, 34 commits, local only)

Built and proven in NixOS VM tests (real services, no real DNS, Kanidm or
Hetzner):

- `hosting.odoo`: Odoo 19 Community + PostgreSQL 17 behind the public Traefik.
  VM test `hestia-odoo-vm`, 11 subtests green: login 200, loopback-only
  listeners, websocket (gevent) process, OCA `auth_oidc`,
  `l10n_nl_tax_statement` and `report_xlsx` install, wkhtmltopdf renders under
  the sandbox, the admin password is only in the process environment.
  Measured: 273 MiB for the whole Odoo cgroup on an empty database.
- `hosting.mail`: Stalwart with its stores in PostgreSQL, declared accounts
  (`catchall`, `bounce`, `odoo`), DKIM, STARTTLS submission, certificate
  exported from Traefik. VM test `hestia-mail-vm`, 13 subtests on two VMs
  green: IMAP login and delivery, restart survival, no open relay,
  catch-all, must-match-sender, DKIM, certificate export, firewall from
  another machine. Not covered: the relay (see 3.8).
- `hosting.backup`: restic to its own Storage Box sub-account; pg_dump of the
  `odoo` and `stalwart` databases plus the filestore. Off until the
  sub-account exists. The restore ran only against a local repository.
- Monitoring: public probes for the Odoo login and the mail ports, with
  alerts. Kanidm client for Odoo (`homelab.access.odoo`, RS256 legacy crypto).
- Public ingress, path denial (`/web/database`), restic without TrueNAS.

Not proven: anything on the real hestia, the Kanidm login flow, Peppol, mail
delivery to Gmail/Outlook, the relay, a restore from the real Storage Box.
Checklists: `docs/hestia-odoo-mail-owner-tasks.md`,
`docs/hestia-odoo-mail-secrets.md`, `docs/odoo.md`, `docs/mail.md`,
`docs/hestia-mail-dns.md`, `docs/hestia-restore.md`.

## 2. Decisions so far (owner, 2026-11-30)

- Q1 Odoo Online, version 19, **invoicing only**.
- Q2 Wants Odoo 20 "anyway". REOPENED, see 3.1.
- Q3 Stalwart. DECIDED.
- Q4 Webmail yes, no old mail to import. DECIDED. Roundcube is rejected;
  the owner chooses the product (Stalwart serves IMAP/JMAP/SMTP, so any IMAP
  or JMAP webmail fits). Mailbox list: Q14.
- Q5 Relay on 587 first, direct once Hetzner unblocks 25. DECIDED.
- Q6 DNS records added by hand by the owner; the agent supplies the exact
  record list. DECIDED.
- Q7 Single user (owner), public URL `odoo.vanwaaijproductions.com` because
  of the customer portal. DECIDED.
- Q8 Kanidm login. DECIDED (mechanism in section 5).
- Q9 Peppol ID `0106:95570411`, registered through Odoo. DECIDED.
- Q10 VAT (BTW): only the report is needed. DECIDED; see 3.3 and Q15.
- Q11 Asked for software that avoids a bigger server. ANSWERED in 3.4:
  stay on 4 GB, measure after Odoo is up.
- Q12 Backups like TrueNAS: restic to the Hetzner Storage Box. DECIDED;
  details in 4.
- Q13 Subscription ends 2027-01-17. DECIDED. This is the hard date.

## 3. Findings

### 3.1 Odoo 19 or 20

- Odoo 20 was released 2026-09-24; its `20.0` branch exists and has a
  nightly source tarball (`nightly.odoo.com/20.0/nightly/src/...`, HTTP 200).
- nixpkgs in this flake has `odoo17`, `odoo18`, `odoo19` only. Odoo 20 means
  our own package, copied from `odoo19/package.nix` (fetchzip of the
  nightly + python deps), and its dependency list may differ. Unproven.
- The two community modules we need are **not on 20.0 yet**:
  - OCA `auth_oidc` (Kanidm login): branch 19.0 has it; 20.0 has no module.
    Odoo core `auth_oauth` only does the implicit flow (`response_type=token`),
    which Kanidm does not accept (it requires code flow with PKCE S256).
  - OCA `l10n_nl_tax_statement` (BTW report): 19.0 has it; the 20.0 migration
    is an open OCA issue.
- After the subscription ends there is no Odoo upgrade service. Community to
  Community upgrades use OpenUpgrade or a manual migration.
- Odoo's policy is to support the three latest versions (verify the 19 end
  date in P0), so 19 is not urgent.

Recommendation: **land on 19 Community by 17 Jan**, move to 20 in 2027 when
`auth_oidc` and `l10n_nl_tax_statement` have 20.0 versions. Optional, to
keep the door open: while still subscribed, request a free *test upgrade* of
the Online database to 20 and download the upgraded copy as a reference
(verify in P0 that Online databases allow this).
Alternative (B): go to 20 now. Needs the test upgrade to succeed, our own
odoo20 package, and porting two modules, inside 48 days. Not recommended.

### 3.2 Odoo Enterprise to Community

- The Online backup contains Enterprise modules. They must be uninstalled
  before the dump works on Community. With invoicing only the loss should be
  small: Enterprise views and dashboards, Studio fields if any, bank
  synchronisation, Accounting reports.
- Odoo Online backups can be downloaded by the owner from the database
  manager (verify; the owner must do this).
- Odoo has `odoo neutralize` for restored copies (disables outgoing mail
  and crons). Verify that it also stops Peppol (see 6).

### 3.3 VAT report

Community Invoicing has no BTW report. On 19: OCA `l10n_nl_tax_statement`
(needs checking against Odoo 19 Community + `l10n_nl`). Note: **Q4 2026 is
filed in January 2027**, after Enterprise is gone, so the report must work
on the new system by then (Q15: monthly or quarterly?).

### 3.4 Size of hestia

Today: 3.8 GB RAM, about 0.7 GB used, 3.9 GB swap, 25 GB disk free.
Rough estimate (to be replaced by measurement in P2): PostgreSQL 0.2 GB,
Odoo with 2 workers 1 to 1.5 GB, Stalwart 0.2 GB, Roundcube + PHP-FPM
0.1 GB, Traefik/Tailscale/Lodestar already counted. That fits in 4 GB with
room, if orakel does not also land there. No other software replaces the
need: the mail server and Odoo are the load, and the lighter invoicing
tools would lose the Odoo data, portal and Peppol integration. If P2
shows pressure: first `workers = 1`, then Hetzner rescale (verify whether
the CPU/RAM-only rescale can be reverted).

Measured since (VM tests, empty databases): Odoo cgroup 273 MiB, Stalwart
floor 38 MiB. Both far below the estimates; real data will grow them.

### 3.5 Hetzner mail ports

Measured from hestia on 2026-11-30: outbound 25 and 465 blocked, 587 open.
Hestia has been up since about 2026-11-11, so the one-month mark is
about 2026-12-11. Relay on 587 until then (Q16). Inbound 25 is not blocked.

### 3.6 Kanidm reachability

`id.vanwaaij.com` resolves to the home IP (85.145.242.13), but a connection
from hestia timed out. Odoo calls Kanidm server to server (token + userinfo),
so hestia needs a path: a Tailscale Service grant for `svc:id` to
`tag:hestia` (the tag is also not yet in `tagOwners` per the host file).
The owner's browser reaches Kanidm over the tailnet or home DNS as for
other apps.

### 3.7 Capacity with orakel as well (owner idea, 2026-11-30)

Idea: move orakel-theater to hestia temporarily, reinstall `primary-server`,
keep hestia as fallback (the original hosting plan, Part II of
`2026-11-10-lodestar-hosting-platform-design.md`). Measured on hestia today
(read-only ssh): 2 shared AMD EPYC vCPU, 3.8 GB RAM of which 0.72 GB used,
2 GB zram + 2 GB disk swap (15 MB used), no memory pressure, load 0.1,
`/` 35 GB with 25 GB free, `/nix/store` 8.1 GB.
Orakel's current shape (from its repo, not from primary-server): Go backend
with SQLite + `uploads/`, plus a Next.js frontend, two containers; SMTP goes
out through `h57.mijn.host:587`, so it does not depend on Stalwart.

New fact (owner screenshot of the Hetzner console, 2026-11-30):
`primary-server` is a CX33, x86, 80 GB, eu-central, running. By Hetzner's
CX line that is 4 vCPU and 8 GB RAM (spec to verify). So after its
reinstall it has twice hestia's RAM and disk. Options: (1) Odoo + mail on
hestia now, orakel stays on primary-server (no dependency chain, fits the
17 Jan date); (2) move orakel to hestia, reinstall primary-server, put
Odoo + mail there (longer critical path: orakel move, reinstall, then
Odoo); (3) the owner's original: orakel back on primary-server after the
reinstall, hestia as fallback. Recommendation: (1) now, revisit (3) after
Odoo and mail are stable. Also relevant to Q17: Hetzner's port 25 rule is
per account and needs a month and a paid invoice; if hestia is in the same
account as primary-server the account is old enough and the limit request
can be filed now.

Budget, ESTIMATES in GB (to be replaced by measurement):

- already running: 0.72
- Odoo (invoicing only, 2 workers): 0.7 to 1.2 (one outside benchmark
  measured Odoo 20 at 0.46 at rest and 0.68 after use, with more apps)
- PostgreSQL: 0.15 to 0.3
- Stalwart: 0.15 to 0.3
- webmail: not chosen (Roundcube would have been about 0.1)
- orakel backend + Next.js frontend: about 0.3 to 0.4 (guess; ask for
  `docker stats` from primary-server)
- total about 2.1 to 3.1 of 3.8 GB, plus 4 GB swap.

Verdict: fits on paper, with little headroom. Risks: a Nix evaluation or
build on the box while everything runs (every host builds its own system;
2 GB hosts were OOM-killed evaluating, 4 GB was fine on an idle host);
orakel ticket-sale bursts coinciding with Odoo crons on 2 shared vCPUs;
disk: Odoo closure + Postgres + mail + orakel images/uploads + two Nix
generations is roughly 8 to 12 GB (estimate) against 25 GB free.
Mitigations: build off the box (cache VM, as in the hosting design) so
hestia only substitutes; `MemoryMax` on Odoo, `MemoryHigh` on Stalwart so
the OOM killer cannot pick PostgreSQL; Nix GC policy; Odoo `workers = 1`
if needed; measure in P2 before orakel moves. If the numbers fail: Hetzner
CPU/RAM rescale to CX33 (8 GB; price and reversibility to verify) is the
first step; a second small node is the next.

Ordering: the Odoo date (2027-01-17) is hard, the orakel move has no date.
Do not put live ticket sales on hestia while Odoo and mail are still being
brought up (P1 to P4). Fast option for the temporary orakel stay: run the
existing GHCR images with Docker (`modules/server/services/docker.nix`
exists) instead of waiting for the Nix packaging (Part II P3); costs about
0.1 to 0.15 GB RAM for dockerd and 1 GB or less of disk (estimate), and
needs the GHCR pull token. Single-node caveat: hestia as orakel's fallback
shares fate with Odoo and mail.

### 3.8 Findings from the builds

- **Relay certificate:** Stalwart trusts only Mozilla's bundled roots for
  outbound TLS and ignores the system store. The relay provider (Q16) must
  use a certificate from a Mozilla-trusted CA. The relay path could not be
  tested honestly in a VM for the same reason.
- **Hestia is not monitored:** `tools.monitoringTargetsFrom` skips a host
  without a LAN address, so the monitor scrapes nothing from hestia and its
  Alloy tries to push logs to a home LAN address. Only the new external
  probes and the backup's own check cover it (Q22).
- **Insecure Python library:** odoo19 imports PyPDF2; nixpkgs marks it
  insecure. The module permits that exact version, only on hosts that enable
  Odoo (Q21).
- **nixpkgs bug:** the nixpkgs Odoo module single-quotes each addon path, so
  Odoo skips every addon with a warning; our module forces the right form.
  Worth reporting upstream.
- **VM test trap:** `grep -q` at the end of a pipe makes some NixOS test
  assertions flaky and some negative assertions vacuous. Two of ours were;
  other tests in the repo may be.
- **Healthchecks:** the free plan allows 20 checks; 18 are used.

### 3.9 First start, one-off

A fresh `stalwart` database downloads 8.6 MiB of ASN data from a CDN once.
Harmless; it only matters if hestia's egress is locked down.

## 4. Target architecture

```
 internet --25/587/993--> Stalwart (hestia)
 internet --80/443-----> Traefik (public, ACME HTTP-01)
        odoo.vanwaaijproductions.com   -> Odoo 127.0.0.1:8069 (+8072)
        mail.vanwaaijproductions.com   -> serves nothing publicly; its
                                          certificate is exported to Stalwart
        (webmail host: after the owner picks a product)
 Odoo --587 auth--> Stalwart --> relay (587) / later direct (25)
 Odoo <--IMAP (catchall@, bounce@)-- Stalwart
 Odoo --HTTPS--> peppol.api.odoo.com (Odoo polls; no inbound webhook)
 Odoo --OIDC--> Kanidm (id.vanwaaij.com via Tailscale Service)
 restic --> Hetzner Storage Box (own sub-account) nightly
```

Nix modules (repo rules: always imported, gated by own option, folder matches
condition): `modules/server/services/odoo.nix` (`services.odoo`,
PostgreSQL, addons: OCA `auth_oidc`, `l10n_nl_tax_statement`),
`modules/server/hosting/mail.nix` (Stalwart, stores in PostgreSQL, firewall,
certificate export), `modules/server/hosting/backup.nix`, public entrypoint
and path denial in `modules/server/hosting/traefik.nix`,
`homelab.access.odoo.oidc` for the Kanidm client. The Odoo module lives in
`modules/server/hosting/odoo.nix`. `hosts/servers/hestia.nix` only enables
options.

Odoo hardening for a public URL: `list_db = False`, `dbfilter` fixed,
strong `admin_passwd` from opnix, `proxy_mode = true`, database manager
paths blocked at Traefik, native password login disabled once Kanidm works
(keep one break-glass user with TOTP), fail2ban or Traefik rate limit on
`/web/login`.

Backups: nightly `pg_dump -Fc` of `odoo` and `stalwart` (mail data and blobs
are inside PostgreSQL, so one logical dump covers both consistently) plus
the Odoo filestore and the DKIM key, restic to a **separate Storage Box
sub-account and repository** for hestia (internet-facing: its key must not
touch the homelab's repository). Replication is not a backup. A restore
from the real repository is an exit criterion and an owner task.

## 5. Mail and Odoo wiring

- Outgoing: Odoo `ir.mail_server` to Stalwart submission (587, STARTTLS,
  auth); From addresses on `vanwaaijproductions.com` so SPF, DKIM, DMARC
  align. Stalwart sends through a 587 relay until port 25 is unblocked
  (relay provider: Q16).
- Incoming: Odoo fetchmail over IMAP for `catchall@` and `bounce@`; Odoo
  alias domain `vanwaaijproductions.com`. Up to about 5 minutes delay.
- DNS records (owner adds them by hand in Cloudflare, DNS-only, never
  proxied): A for `mail` and `odoo` (hestia has no public IPv6, so no
  AAAA), MX, SPF, DKIM (public key in `/var/lib/stalwart/dkim/mail.dns` on
  hestia), DMARC, TLS-RPT; MTA-STS and autoconfig later (they need an HTTPS
  host). rDNS (PTR) is set by the owner in the Hetzner console to
  `mail.vanwaaijproductions.com`. The exact list is
  `docs/hestia-mail-dns.md`; `scripts/check-hestia-mail-dns.sh` checks it
  with `dig`. **Wildcard:** `*.vanwaaijproductions.com` is a CNAME to
  `server.vanwaaijproductions.com` (primary-server), so `mail.` and `odoo.`
  resolve there until the explicit A records exist.
- Webmail: not decided (Q18). Nothing is installed.
- Kanidm: OCA `auth_oidc` with a Kanidm OAuth2 client. Kanidm requires PKCE
  and signs ES256 by default, but `auth_oidc` only accepts RS256, so the
  client enables Kanidm's per-client legacy crypto (RS256). The real login
  flow is untested until hestia can reach Kanidm (tag, grant, DNS: owner
  tasks).

## 6. Peppol

- Verified public facts about the current registration (Peppol Directory,
  2026-11-30): `0106:95570411`, name "Van Waaij Productions", registered
  2026-07-02, receives Invoice and CreditNote in BIS Billing 3.0, NLCIUS
  and self-billing.
- Odoo 19 code (`account_peppol`): a restored copy of a database can take
  over the connection. The proxy tracks a token version; the old database
  then gets "connection superseded" and must register again. So the
  intended migration path is: restore the dump on the new server, resync.
- **Hazard:** any restore of the live dump used for rehearsal can supersede
  production if it reaches the Peppol proxy in production mode. Rehearsals
  must run with `odoo neutralize` and the Peppol mode set to test/demo
  before the first start, and outbound access to `peppol.api.odoo.com`
  blocked on the rehearsal host.
- Fallbacks if resync does not work: deregister in the Online DB then
  register `0106:95570411` fresh on the new one (a short receive gap; do it
  on a quiet day), or move to another certified access point.
- Not verified: that Odoo's proxy accepts a self-hosted Community database
  (it has a server-side `db_invalid` check). P0 spike with the test
  endpoint `peppol.test.odoo.com`.

## 7. Phases and calendar (estimates, hard date 2027-01-17)

**P0: spikes and owner tasks (by about 2026-12-04)**

- Owner: download an Online backup (with filestore); ask Odoo for a test
  upgrade to 20 (optional); look up Hetzner invoice and account age.
- Agent: throwaway Odoo 19 Community, OCA `auth_oidc` against a test
  Kanidm client, `account_peppol` in demo/test mode, restore of the backup
  with neutralize. Exit: login works through Kanidm; a test Peppol send
  and receive work (or fallback chosen); backup restores with Enterprise
  modules removed.

**P1: public front door on hestia (by about 2026-12-08)**

- Public Traefik entrypoint, ACME HTTP-01, firewall, `tag:hestia` in the
  Tailscale policy, `svc:id` grant. Exit: valid certificate on a test host.

**P2: Odoo on hestia + backups (by about 2026-12-14)**

- Exit: Kanidm login on `odoo.vanwaaijproductions.com`; measured memory;
  restic restore of a test dump verified.

**P3: Stalwart (by about 2026-12-18)**

- Relay on 587. Exit: Gmail and Outlook accept a test message with SPF,
  DKIM, DMARC pass; inbound mail arrives; webmail login works once a webmail is chosen. Port 25
  limit request filed when eligible (about 2026-12-11 or later).

**P4: Odoo and mail connected (by about 2026-12-23)**

- Exit: an invoice mail is delivered from Odoo and a customer reply threads
  back onto the invoice.

**P5: rehearsal migration (2026-12-28 to 2027-01-06)**

- Neutralized restore, compare totals, open invoices, PDFs, BTW report
  for a past quarter against the Online figures. Exit: owner signs off.

**P6: final migration (2027-01-07 to 2027-01-12)**

- Final backup, restore, Peppol resync, one real Peppol send and receive,
  DNS cut for `odoo.` (mail DNS earlier). Online stays untouched as the
  fallback until 17 Jan.

**P7: cancel (after 2027-01-12)**

- Download final exports (backup, PDFs, reports) before the Online
  database expires; cancel only after P6 passes.

Status 2026-11-30: the code for P1 to P3 exists and is VM-tested on the
branch; applying it to hestia needs the owner tasks first. P0's Peppol and
Kanidm spikes and everything from P4 on are not started.

Gates: Hetzner port 25 (not on the critical path thanks to the relay),
Peppol resync behaviour (P0/P6), the BTW report (Q4 2026 due 2027-01-31),
the owner tasks below.

## 8. Only the owner can do

Download the Online backup; ask for the test upgrade; add the Cloudflare
records (`docs/hestia-mail-dns.md`); set rDNS and file the port 25 limit
request in Hetzner; create the 1Password items listed in
`docs/hestia-odoo-mail-secrets.md`; create the Storage Box sub-account and
read its host key; add `tag:hestia` to the Tailscale policy and a grant for
`svc:id`, and decide how hestia resolves `id.vanwaaij.com`; decide what
monitors hestia itself (3.9); confirm the Peppol re-registration step.
Full checklist: `docs/hestia-odoo-mail-owner-tasks.md`.

## 9. Open questions (numbers stable)

- Q2 REOPENED: Odoo 19 now and 20 later (recommended), or 20 now?
- Q14 Mailboxes: which addresses (for example thijs@, facturen@,
  catchall@, bounce@, no-reply@)? Send-only addresses?
- Q15 VAT: filing monthly or quarterly, and any special scheme (KOR,
  ICP)? Decides the report's required content.
- Q16 Relay provider for outgoing mail until port 25 opens: pick one you
  already have an account with, or a free tier (to verify); needs a sender
  domain verification.
- Q17 Has hestia's Hetzner account paid its first invoice, and is the
  project the same one as `primary-server`? (Port blocks are per account.)
- Q18 Webmail product (any IMAP or JMAP client; not Roundcube).
- Q19 A mailbox for Odoo's incoming mail separate from the catch-all, so
  spam to invented addresses does not land in what Odoo reads?
- Q20 Pyzor (spam signal, sends a digest of each incoming body to a public
  server) is off; turn it on or point it at a server of your own?
- Q21 Accept `PyPDF2` (marked insecure in nixpkgs, parser denial of service)
  as a pinned exception for Odoo 19? Today the module permits it.
- Q22 What monitors hestia itself (disk, memory, failed units, logs)? The
  monitor scrapes nothing from hestia today, so those alerts do not cover it.
