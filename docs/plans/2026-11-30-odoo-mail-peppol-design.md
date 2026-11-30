# Odoo Community + mail server + Peppol on hestia

Status: DRAFT v0.2, not agreed, nothing built. Written 2026-11-30.
Repo: nixos-config. Builds on `2026-11-10-lodestar-hosting-platform-design.md`
(hestia, its Traefik, Lodestar). Uncommitted. v0.1 is kept outside the repo.

Changes since v0.1: owner answered Q1 to Q13 (section 2); added the
calendar to 17 Jan (section 7), the Peppol migration hazard (section 6), the
Odoo 19 vs 20 finding (section 3.1), Kanidm login findings (section 5),
and new questions Q14 to Q16.

## 1. Goal

Cancel the Odoo Online subscription (ends **2027-01-17**). Run Odoo
Community on `hestia` at `odoo.vanwaaijproductions.com` (public, with the
customer portal). Run Stalwart mail + webmail for `vanwaaijproductions.com`
on hestia, wired into Odoo. Keep Peppol (`0106:95570411`) working.
Sign-in to Odoo through Kanidm.

## 2. Decisions so far (owner, 2026-11-30)

- Q1 Odoo Online, version 19, **invoicing only**.
- Q2 Wants Odoo 20 "anyway". REOPENED, see 3.1.
- Q3 Stalwart. DECIDED.
- Q4 Webmail yes, no old mail to import. DECIDED. Mailbox list: Q14.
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
- Roundcube + PHP-FPM: about 0.1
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

## 4. Target architecture

```
 internet --25/587/993--> Stalwart (hestia)
 internet --80/443-----> Traefik (public, ACME HTTP-01)
        odoo.vanwaaijproductions.com   -> Odoo 127.0.0.1:8069 (+8072)
        webmail.vanwaaijproductions.com-> Roundcube
        mail.vanwaaijproductions.com   -> Stalwart admin/JMAP (restricted)
 Odoo --587 auth--> Stalwart --> relay (587) / later direct (25)
 Odoo <--IMAP (catchall@, bounce@)-- Stalwart
 Odoo --HTTPS--> peppol.api.odoo.com (Odoo polls; no inbound webhook)
 Odoo --OIDC--> Kanidm (id.vanwaaij.com via Tailscale Service)
 restic --> Hetzner Storage Box (own sub-account) nightly
```

Nix modules (repo rules: always imported, gated by own option, folder matches
condition): `modules/server/services/odoo.nix` (`services.odoo`,
PostgreSQL, addons: OCA `auth_oidc`, `l10n_nl_tax_statement`),
`modules/server/services/mail/` (Stalwart, Roundcube, ACME, firewall),
public entrypoint in `modules/server/hosting/traefik.nix`,
`homelab.access.odoo.oidc` for the Kanidm client, a hestia backup module.
`hosts/servers/hestia.nix` only enables options.

Odoo hardening for a public URL: `list_db = False`, `dbfilter` fixed,
strong `admin_passwd` from opnix, `proxy_mode = true`, database manager
paths blocked at Traefik, native password login disabled once Kanidm works
(keep one break-glass user with TOTP), fail2ban or Traefik rate limit on
`/web/login`.

Backups: nightly `pg_dump` + filestore + Stalwart data, restic to the
Storage Box. Recommendation: a **separate sub-account and repository**
for hestia, because hestia is internet-facing and its key must not be able
to touch the homelab's repository. The existing `backup.restic` module is
driven from nixos-manager with an SSH agent, so hestia needs its own small
module (Q12 follow-up in P2). Restore test is an exit criterion.

## 5. Mail and Odoo wiring

- Outgoing: Odoo `ir.mail_server` to Stalwart submission (587, STARTTLS,
  auth); From addresses on `vanwaaijproductions.com` so SPF, DKIM, DMARC
  align. Stalwart sends through a 587 relay until port 25 is unblocked
  (relay provider: Q16).
- Incoming: Odoo fetchmail over IMAP for `catchall@` and `bounce@`; Odoo
  alias domain `vanwaaijproductions.com`. Up to about 5 minutes delay.
- DNS records (owner adds them by hand in Cloudflare, DNS-only, never
  proxied): A/AAAA for `mail`, `webmail`, `odoo`, MX, SPF, DKIM (key comes
  out of Stalwart), DMARC, MTA-STS, TLS-RPT, autoconfig. rDNS (PTR) is set
  by the owner in the Hetzner console to `mail.vanwaaijproductions.com`. The
  exact record list is generated in P3 from the running server.
- Webmail: Roundcube (`services.roundcube`), IMAP login with the mailbox
  password.
- Kanidm: OCA `auth_oidc` with a Kanidm OAuth2 client (basic auth, PKCE,
  ES256). Risk: Odoo's OIDC module and Kanidm have to agree on token
  signing; proven in the P0 spike.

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

**P3: Stalwart + Roundcube (by about 2026-12-18)**

- Relay on 587. Exit: Gmail and Outlook accept a test message with SPF,
  DKIM, DMARC pass; inbound mail arrives; webmail login works. Port 25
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

Gates: Hetzner port 25 (not on the critical path thanks to the relay),
Peppol resync behaviour (P0/P6), the BTW report (Q4 2026 due 2027-01-31).

## 8. Only the owner can do

Download the Online backup; ask for the test upgrade; add the Cloudflare
records; set rDNS and file the port 25 limit request in Hetzner; create the
1Password items (Odoo admin password, Stalwart admin, relay credentials,
Storage Box sub-account); confirm the Peppol re-registration step.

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
