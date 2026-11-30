# Mail for vanwaaijproductions.com (Stalwart on hestia)

Operator's manual for `modules/server/hosting/mail.nix`. Design:
`docs/plans/2026-11-30-odoo-mail-peppol-design.md`. Secrets:
`docs/hestia-odoo-mail-secrets.md`. What only the owner can do:
`docs/hestia-odoo-mail-owner-tasks.md`.

Everything below is **marked** for where it comes from:

- **[src]** read out of the source of the exact version in this flake (Stalwart
  0.15.5, Odoo 19.0.20260104, Traefik 3.7.13). The file is named, so it can be
  checked again after an upgrade.
- **[unverified]** not proven on a running system. **Nothing in this document has
  been run**: slice B1 built and evaluated the configuration, it never started
  Stalwart. Treat every [unverified] line as the thing to check first.

## What runs

```
 internet --25-------> Stalwart     inbound mail for @vanwaaijproductions.com
 internet --587------> Stalwart     submission: authenticated, STARTTLS
 internet --993------> Stalwart     IMAP over TLS (Odoo, and a human client later)
 internet --80/443---> Traefik      ACME for mail.vanwaaijproductions.com; every
                                    other request to that host gets 403
 Traefik  --8080-----> Stalwart     JMAP, the management API and the web interface,
                                    on 127.0.0.1 only
 Stalwart --5432-----> PostgreSQL   unix socket /run/postgresql, database `stalwart`
 Odoo     --587------> Stalwart     outgoing invoice mail
 Odoo     <--993-----  Stalwart     catchall@ and bounce@, fetched every 5 minutes
 Stalwart --587------> relay        all outgoing mail, once a relay is chosen (Q16)
```

| Port | Listener | Open to | Why |
|---|---|---|---|
| 25 | `smtp` | the internet | Inbound mail. No authentication, and relaying is refused unless the session is authenticated [src: `session.rcpt.relay` defaults to `!is_empty(authenticated_as)`, `crates/common/src/config/smtp/session.rs`]. |
| 587 | `submission` | the internet | Submission. Authentication is required because the port is not 25, and PLAIN/LOGIN are only offered once the session is TLS [src: `session.auth.require` is `local_port != 25`, `session.auth.mechanisms` is `[plain, login, oauthbearer, xoauth2]` only under `local_port != 25 && is_tls`, same file]. |
| 993 | `imaps` | the internet | IMAP with implicit TLS (`tls.implicit = true`). There is no plain 143. |
| 8080 | `http` | `127.0.0.1` | JMAP, the management API (`/api/...`) and the web interface. TLS is off on this listener; Traefik is in front of it. |

Not enabled: 465 (implicit-TLS submission - one sender, and 465 is blocked
outbound here anyway), 143, POP3, ManageSieve.

The firewall opens 25, 587 and 993 and nothing else; `services.stalwart.openFirewall`
is deliberately **not** used, because it opens every port any listener binds -
including the loopback HTTP one, whose port it reads off the bind address
[src: `parsePorts` in `nixos/modules/services/mail/stalwart.nix`]. The eval check
`checks.x86_64-linux.hestia-mail` asserts both halves of that: every non-loopback
listener port is open, no loopback one is, and the ports this module adds are
exactly the non-loopback listener ports.

## Where the settings live (read this before editing anything)

Stalwart keeps its configuration in **two** places [src: `crates/common/src/manager/`]:

- keys matching `config.local-keys` come from the configuration file. By default
  that is `store.*`, `directory.*`, `server.*`, `certificate.*`, `tracer.*`,
  `authentication.fallback-admin.*`, `cluster.*` and the five `storage.*`
  selectors;
- everything else lives in the data store, i.e. in PostgreSQL, where the web
  interface edits it.

The file still wins for every key it sets, local or not: the database is merged
into the file's keys with `or_insert` [src: `boot.rs`]. The cost is one
`"Database key defined in local configuration, this might cause issues"` warning
per such key at every start - from this module that is `session.auth.*`,
`signature.*`, `report.domain`, `http.use-x-forwarded` and, when there is a relay,
`queue.*`, plus `resolver.*`, `spam-filter.resource` and `webadmin.*` which the
nixpkgs module sets. **Those warnings are expected.** What they mean in practice:
editing one of those settings in the web interface appears to work and is undone
by the next restart. Change them in `modules/server/hosting/mail.nix` instead.

## The certificate

Traefik owns ports 80 and 443 on hestia, so Stalwart cannot answer an HTTP-01 or
TLS-ALPN-01 challenge itself, and DNS-01 is out because the zone is edited by
hand. So:

1. `hosting.mail` declares a public Traefik site for `mail.vanwaaijproductions.com`.
   A `Host(...)` router is what makes Traefik's Let's Encrypt resolver ask for the
   name at all. Every path on it is denied to everyone but loopback
   (`denyPathPrefixes = [ "/" ]`), so the management interface and JMAP are
   reachable from the node and from nowhere else.
2. Traefik writes the certificate into `/var/lib/traefik/acme.json`.
3. `stalwart-tls.service` reads that file, pulls out the entry whose `domain.main`
   or `domain.sans` is the mail host, base64-decodes the pair into
   `/var/lib/stalwart/tls/{cert.pem,key.pem}` (key `0400`, owned by `stalwart`),
   and restarts Stalwart **only if the content changed**
   [src: the store's shape is `pkg/provider/acme/provider.go` and
   `pkg/types/domains.go` in Traefik 3.7.13].
4. `stalwart-tls.path` watches `acme.json` (`PathChanged`), so a renewal triggers
   the export; the service also runs once at boot, because a renewal that happened
   while the host was down fires no event.

Why not `security.acme` with `listenHTTP` on a loopback port and a Traefik route
for `/.well-known/acme-challenge/`: Traefik registers its own challenge router
with `Priority: math.MaxInt` on the challenge entrypoint, so no file-provider
router can take that path from it [src: `pkg/provider/traefik/internal.go`]. It
would only become possible by setting `allowACMEByPass` on the entrypoint, which
puts Traefik's own renewals at the mercy of our router. Dropped.

Failure modes:

- **No A record yet, or ACME failing.** No certificate in Traefik's store, so the
  export writes nothing and Stalwart runs *without* a certificate: port 25 still
  accepts mail in the clear, 587 refuses PLAIN and LOGIN (they need `is_tls`) and
  993 fails the handshake. Stalwart logs a `certificate.default` build error and
  keeps running - a missing certificate is not fatal, because the TLS acceptor is
  built with a dynamic resolver [src: `crates/common/src/config/server/listener.rs`,
  `parse_tcp_acceptors`]. [unverified]
- **Renewal.** Stalwart reads the certificate once, when it parses its
  configuration, and handles no SIGHUP [src: `crates/utils/src/lib.rs`,
  `wait_for_shutdown` waits for SIGTERM and SIGINT only], so the export restarts
  it. That is a few seconds of downtime roughly every 60 days; a sending server
  retries. `GET /api/reload/certificate` would avoid the restart but needs an
  administrator token over HTTP [src: `crates/http/src/management/reload.rs`], so
  it was not worth the extra moving parts.
- **No entry for the mail host in Traefik's store, or no store at all.** The
  export says so and exits 0, leaving whatever pair is already there in place.
- **A corrupt store.** `jq` fails, so `stalwart-tls.service` fails and shows up in
  `systemctl --failed` - deliberately loud. Stalwart still starts (it only
  `wants` the export) and keeps serving the certificate it already has, so the
  effect is a certificate that stops being renewed rather than mail that stops.

Both of those, and the renewal path, were exercised against a synthetic
`acme.json` in Traefik's real shape; see the slice B1 report.

Check it:

```sh
sudo systemctl status stalwart-tls.service
sudo openssl x509 -in /var/lib/stalwart/tls/cert.pem -noout -subject -enddate
openssl s_client -connect mail.vanwaaijproductions.com:993 -servername mail.vanwaaijproductions.com </dev/null 2>/dev/null | openssl x509 -noout -subject -enddate
openssl s_client -starttls smtp -connect mail.vanwaaijproductions.com:587 </dev/null 2>/dev/null | head -20
```

## DKIM

The key is generated on the host at the first start, not in the Nix store (a
store path is world-readable), and persists in the state directory, so the
published record stays valid across rebuilds:

- private key: `/var/lib/stalwart/dkim/mail.key`, mode `0400`, owner `stalwart`
- the DNS record's value, ready to paste: `/var/lib/stalwart/dkim/mail.dns`,
  mode `0444`

```sh
sudo cat /var/lib/stalwart/dkim/mail.dns
# v=DKIM1; k=rsa; p=MIIBIjANBgkqh...
```

Publish it as a TXT record on `mail._domainkey.vanwaaijproductions.com`
(`mail` is `hosting.mail.dkim.selector`). RSA 2048, so the value is 410
characters: that is **two** of DNS's 255-character strings, which resolvers
concatenate and Cloudflare's interface splits for you. Paste it as one value.
[verified by running the generator: 392 base64 characters for a 2048-bit key,
and the record is the public half of the key beside it]

Signing needs no further configuration: Stalwart's default signing expression is
`['rsa-' + sender_domain, 'ed25519-' + sender_domain]` when the sender's domain is
local, and a name that resolves to no signature is skipped, so the one signature
this module declares - named `rsa-vanwaaijproductions.com` - signs everything this
domain sends [src: `crates/common/src/config/smtp/auth.rs`, the default of
`auth.dkim.sign`, and `crates/smtp/src/inbound/data.rs`, which does
`if let Some(signer) = ...`]. The headers covered are upstream's default: From,
To, Date, Subject, Message-ID [src: `parse_signature` in the same file].

Rotating: change `hosting.mail.dkim.selector`, apply (a new key is generated),
publish the new record, and remove the old record once nothing signed with it is
still in flight.

Verify after the first send:

```sh
dig +short TXT mail._domainkey.vanwaaijproductions.com
# and in the received message's headers: dkim=pass header.d=vanwaaijproductions.com
```

[unverified] - the key has never been generated and nothing has been signed.

## Storage and backups

All of Stalwart's storage - the data store, the blob store (so message bodies
too), the full-text index and the lookup store - is the one PostgreSQL database
`stalwart`, owned by the role `stalwart` [src: `crates/store/src/config.rs`: a
`postgresql` store registers itself as all four]. There is **no database
password**: Stalwart connects over the unix socket `/run/postgresql` as the
`stalwart` user, which PostgreSQL authenticates with its `local all all peer`
rule. The socket is recognised because tokio-postgres treats a host that starts
with a slash as a socket directory [src: tokio-postgres 0.7.16 `src/config.rs`,
`host` calls `host_path`; deadpool-postgres 0.14.1 passes the value through].

That is the point of the choice: one logical dump of the host's PostgreSQL holds
both the mail and the invoices, and there is no RocksDB or SQLite file that has to
be copied while it is open. Stalwart's own default is RocksDB.

```sh
# what a backup of the mail is (restic comes in a later slice)
sudo -u postgres pg_dump -Fc stalwart > /var/backup/stalwart.dump
sudo -u postgres psql -c "select pg_size_pretty(pg_database_size('stalwart'))"
```

Connections: Stalwart's pool is 8, Odoo opens `db_maxconn` (8) per process for
`workers + 2` processes, against PostgreSQL's `max_connections = 64`. The eval
check asserts the three together, so raising one without the other fails the
build.

## Accounts and the first start

Accounts are declarative. They are principals of Stalwart's `memory` directory
[src: `crates/directory/src/backend/memory/config.rs`], which is the only
directory 0.15.5 can take out of a configuration file. Consequences:

- `hosting.mail.accounts` is the whole truth. An account removed there is gone
  after the next restart (its stored mail is not, until the account is purged).
- Accounts **cannot** be created or given a new password in the web interface.
  That is the trade: no provisioning step, no admin API call, and the passwords
  come from 1Password.
- The password is read from a `%{file:...}%` macro pointing into
  `/run/stalwart/secrets/`, which `stalwart-prepare` fills from the systemd
  credentials before Stalwart starts, stripping the trailing newline a secret
  manager may add (Stalwart compares the file's bytes with the password as typed
  [src: the last branch of `verify_secret_hash`,
  `crates/directory/src/core/secret.rs`]). A missing or empty credential makes the
  pre-start script exit 1, so no account can ever come up with an empty password.

The three accounts this module creates for Odoo:

| Login | Address | What it is |
|---|---|---|
| `catchall` | `catchall@vanwaaijproductions.com` **and `@vanwaaijproductions.com`** | The catch-all. Mail for any address of the domain that no other mailbox claims lands here, which is how replies to Odoo's invoice aliases arrive. Odoo fetches it over IMAP. |
| `bounce` | `bounce@vanwaaijproductions.com` | Delivery failures. Odoo fetches it over IMAP. |
| `odoo` | `odoo@vanwaaijproductions.com` | The submission account, for outgoing mail on 587. Nothing reads its mailbox. |

Two details worth knowing:

- The catch-all is the bare alias `@vanwaaijproductions.com`: an unknown recipient
  is looked up a second time as `@<its domain>` [src: `to_catch_all` in
  `crates/common/src/addresses.rs`; `session.rcpt.catch-all` defaults to enabled].
  An exact address always wins over it, which is why `bounce@` still goes to the
  `bounce` mailbox. Sub-addressing (`name+tag@`) is on by default too, and falls
  back to `name@`.
- The same `@domain` entry would also let that account send from any address of
  the domain [src: `crates/smtp/src/inbound/mail.rs`: `e.starts_with('@') &&
  address_lcase.ends_with(e)`], and the two cannot be separated, so **at most one
  account may be the catch-all** (the directory maps an address to the first
  principal that claims it, so a second one would silently receive nothing). The
  module asserts it.
- Odoo needs to send with envelope senders it does not own, so the `odoo` account
  is exempted from `session.auth.must-match-sender` by login, and nothing else is
  [src: `authenticated_as` is the principal's name,
  `crates/smtp/src/inbound/auth.rs`].

### Adding a mailbox

Three steps. (The mailbox list itself is still owner decision Q14.)

1. In `hosts/servers/hestia.nix`:

   ```nix
   hosting.mail.accounts.thijs = {
     # address defaults to thijs@<domain>
     aliases = [ "info@vanwaaijproductions.com" ];
     admin = true;                    # may use Stalwart's web interface
     description = "Thijs";
   };
   ```

2. Create the 1Password item the module expects:

   ```sh
   op --account KVKXJLIAFVBK5GYLWVS37CJCTE item create --vault Homelab \
     --category login --title stalwart-account-thijs 'password=<generated>'
   ```

   (Another item name goes in `passwordReference`.)

3. Apply. The account can then sign in on 587 and 993 with the login (`thijs`,
   not the address) and that password.

A send-only address is an `aliases` entry on an account nobody reads, or an alias
of an existing mailbox. There is no "forward only" in this module.

### The fallback administrator

`authentication.fallback-admin`, login `admin`, password from the 1Password item
`stalwart-admin`. It exists so the queue and the logs can be reached when no
mailbox can sign in. Through an SSH tunnel to the loopback listener, because the
public site refuses every path from the internet:

```sh
ssh -L 8080:127.0.0.1:8080 hestia     # then http://127.0.0.1:8080, log in as admin
```

(The route through Traefik on 443 works from the node too - that is what the
loopback-only `ipAllowList` is for - but a tunnel to 443 also needs the browser
to send `Host: mail.vanwaaijproductions.com`, so the direct one is simpler.)

[unverified] - the web interface has never been opened.

## How Odoo is wired

All Odoo-side values are state in its database, entered once by hand. Menu paths
and field labels below are **[src]**, read out of this flake's Odoo 19. Note that
19 has no separate `fetchmail` addon: the incoming-mail model lives in `mail`
(`addons/mail/models/fetchmail.py`, `addons/mail/views/fetchmail_views.xml`),
which is why nothing extra has to be installed for it.
Developer mode has to be on: all three menus carry
`groups="base.group_no_one"` [src: `addons/mail/views/mail_menus.xml`,
`addons/base/views/ir_mail_server_views.xml`].

### Outgoing: Settings > Technical > Email > Outgoing Mail Servers

[src: action `Outgoing Mail Servers`, model `ir.mail_server`,
`addons/base/views/ir_mail_server_views.xml`]

| Field (label) | Value |
|---|---|
| Name | `Stalwart` |
| Priority | `10` |
| FROM Filtering | `vanwaaijproductions.com` |
| SMTP Server | `mail.vanwaaijproductions.com` |
| SMTP Port | `587` |
| Connection Encryption | **TLS (STARTTLS), encryption and validation** |
| Authenticate with | `Username` |
| Username | `odoo` |
| Password | the 1Password item `stalwart-account-odoo` |

Then "Test Connection".

Use the host **name**, not `localhost`: the certificate is issued for
`mail.vanwaaijproductions.com`, and "encryption and validation" checks it. The
name resolves to this host's own public address, so the connection leaves and
comes back (Hetzner allows that; outbound 587 is open). If that hairpin turns out
to be a problem, the fix is a `networking.hosts` entry mapping the name to
`127.0.0.1` on hestia - then the connection stays local and the certificate still
matches. [unverified]

`Connection Encryption` values are a selection: `starttls_strict` is "TLS
(STARTTLS), encryption and validation" and `starttls` is "encryption only"
[src: `smtp_encryption` in `addons/base/models/ir_mail_server.py`]. Pick strict.

### Alias domain: Settings > Technical > Email > Alias Domains

[src: action `Alias Domains`, model `mail.alias.domain`,
`addons/mail/models/mail_alias_domain.py`]

| Field | Value | Note |
|---|---|---|
| Name | `vanwaaijproductions.com` | |
| Bounce Alias | `bounce` | Odoo's default [src]; gives `bounce@vanwaaijproductions.com`, which is the `bounce` mailbox |
| Catchall Alias | `catchall` | Odoo's default [src]; gives `catchall@vanwaaijproductions.com`, which is the `catchall` mailbox |
| Default From Alias | `notifications` | Odoo's default [src]. It needs no mailbox: the catch-all receives anything sent to it, and the `odoo` account is allowed to send as it |

The company must use this alias domain (`res.company.alias_domain_id`), which the
Companies form offers once the record exists.

### Incoming: Settings > Technical > Email > Incoming Mail Servers

[src: action `Incoming Mail Servers`, model `fetchmail.server`, form fields in
`addons/mail/views/fetchmail_views.xml`]

Two servers, identical but for the account:

| Field (label) | catchall | bounce |
|---|---|---|
| Name | `Stalwart catchall` | `Stalwart bounce` |
| Server Type | `IMAP Server` | `IMAP Server` |
| Server Name | `mail.vanwaaijproductions.com` | same |
| Port | `993` | `993` |
| SSL/TLS (`is_ssl`) | on | on |
| Username | `catchall` | `bounce` |
| Password | item `stalwart-account-catchall` | item `stalwart-account-bounce` |
| Create a New Record (`object_id`) | **empty** | **empty** |
| Keep Attachments | on | on |

"Create a New Record" stays empty on purpose: with it empty each message is
routed as part of an existing conversation by its headers, which is what threads a
customer's reply onto its invoice. Setting a model would make every message create
a record of that model instead [src: the field's help text,
`addons/mail/models/fetchmail.py`].

Then "Test & Confirm". Creating the first server activates the cron **"Mail:
Fetchmail Service"**, which runs `model._fetch_mails()` every **5 minutes**
[src: `addons/mail/data/ir_cron_data.xml`], so inbound mail reaches Odoo with up
to five minutes of delay. "Fetch Now" on the form forces a round.

## What to verify after the first start

In order; stop at the first failure.

```sh
# 1. the service is up, and nothing in its log is an error rather than a warning
sudo systemctl status stalwart.service
sudo journalctl -u stalwart -b --no-pager | grep -vi "defined in local configuration"

# 2. the secrets arrived and are not empty, and the DKIM key exists
sudo ls -l /run/stalwart/secrets/ /var/lib/stalwart/dkim/ /var/lib/stalwart/tls/

# 3. the three ports listen, and 8080 only on loopback
ss -ltnp | grep -E ':(25|587|993|8080)\b'

# 4. the database was created and Stalwart filled it
sudo -u postgres psql -d stalwart -c '\dt' | head

# 5. the certificate is the one Traefik got
sudo openssl x509 -in /var/lib/stalwart/tls/cert.pem -noout -subject -enddate
```

Then the mail itself. `swaks` is not installed on hestia; run it from a
workstation with `nix run nixpkgs#swaks -- …`, or use `openssl s_client` as below.

| # | Test | Expected |
|---|---|---|
| 1 | `swaks --to catchall@vanwaaijproductions.com --server 127.0.0.1:25` from the host | accepted, and the message appears for the `catchall` account |
| 2 | Send from an outside address (a personal Gmail) to `thijs@vanwaaijproductions.com` | accepted on 25 once the MX record exists (slice B2); until then test with port 25 directly |
| 3 | Send to `nobody-at-all@vanwaaijproductions.com` | lands in the `catchall` mailbox, not rejected |
| 4 | Submission without TLS: `swaks --server mail…:587 --auth PLAIN` without `--tls` | **refused** (PLAIN is only offered on a TLS session) |
| 5 | Submission with STARTTLS and the `odoo` credentials | accepted |
| 6 | Submission with a wrong password | refused, and three failures in a row throttle the session |
| 7 | Relay attempt: unauthenticated session on 25 with a recipient at another domain | **refused** (no open relay) |
| 8 | IMAP: `openssl s_client -connect mail…:993` then `a login catchall <password>` | `a OK` |
| 9 | Odoo: "Test Connection" on the outgoing server, "Test & Confirm" on both incoming ones | all green |
| 10 | Odoo: send an invoice to a Gmail address | arrives, and the headers show `dkim=pass header.d=vanwaaijproductions.com`, `spf=pass` (needs the SPF record, slice B2) |
| 11 | Reply to that invoice mail from Gmail | within 5 minutes the reply is on the invoice in Odoo |
| 12 | Send to an address that does not exist at a real domain | the bounce arrives in the `bounce` mailbox and Odoo marks the message failed |

Tests 10 to 12 need the relay (Q16) or the port 25 limit lifted, and the DNS
records from slice B2. [unverified] - none of this has been run.

## Deliberately missing

- **Webmail.** The owner has not chosen one (not Roundcube). The option
  `hosting.mail.webmail` exists only to reserve the name and **fails the
  evaluation** if set, rather than pretending. Whatever is chosen gets its own
  module and its own public site for `webmail.vanwaaijproductions.com`.
- **The DNS records** other than the two this document asks for (A/AAAA for
  `mail.`, the DKIM TXT): MX, SPF, DMARC, MTA-STS, TLS-RPT and autoconfig are
  slice B2's job, which generates the exact list.
- **The relay**, until Q16 is answered. Without it Stalwart looks up the
  recipient's MX and delivers directly, which cannot work while Hetzner blocks
  outbound 25 on this host: the module prints a warning saying so, and outgoing
  mail would queue and expire. With it, every non-local recipient goes to the
  relay with STARTTLS **required** and no downgrade path.
- **Backups.** `pg_dump` above is the mechanism; wiring it into restic is a later
  slice.
- **A monitoring probe.** `probePaths` is empty for the mail site, because every
  public path on it answers 403 by design. Watching 25/587/993 is a job for the
  monitoring slice.
