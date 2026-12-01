# Mail for vanwaaijproductions.com (Stalwart on hestia)

Operator's manual for `modules/server/hosting/mail.nix`. Design:
`docs/plans/2026-11-30-odoo-mail-peppol-design.md`. Secrets:
`docs/hestia-odoo-mail-secrets.md`. What only the owner can do:
`docs/hestia-odoo-mail-owner-tasks.md`.

Everything below is **marked** for where it comes from:

- **[src]** read out of the source of the exact version in this flake (Stalwart
  0.15.5, Odoo 19.0.20260104, Traefik 3.7.13). The file is named, so it can be
  checked again after an upgrade.
- **[vm]** measured against a running Stalwart in `tests/hestia-mail-vm.nix`
  (`nix build .#checks.x86_64-linux.hestia-mail-vm`), which boots this module's
  configuration with the same accounts, ports, storage and certificate mechanism
  that hestia uses. It is not hestia: no DNS, no internet, a self-signed
  certificate and a hand-written ACME store instead of Traefik's.
- **[unverified]** not proven anywhere. Treat every [unverified] line as the thing
  to check first.

Nothing here has been run **on hestia itself**: the agent has no SSH access to it.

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
| 587 | `submission` | the internet | Submission. Authentication is required because the port is not 25, and PLAIN/LOGIN are only offered once the session is TLS [src: `session.auth.require` is `local_port != 25`, `session.auth.mechanisms` is `[plain, login, oauthbearer, xoauth2]` only under `local_port != 25 && is_tls`, same file]. Note the *second* branch of that setting, `[oauthbearer, xoauth2]` under `local_port != 25` alone: before STARTTLS the session **does** advertise `AUTH`, with those two mechanisms, and `AUTH PLAIN` is answered `554 5.7.8 Authentication mechanism not supported` [vm]. The measured lists are `XOAUTH2 OAUTHBEARER` before STARTTLS and `PLAIN LOGIN XOAUTH2 OAUTHBEARER` after it [vm]. |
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
`signature.*`, `report.domain`, `http.use-x-forwarded`, `asn.type`,
`spam-filter.pyzor.enable` and, when there is a relay, `queue.*`, plus
`resolver.*`, `spam-filter.resource` and `webadmin.*` which the nixpkgs module
sets - **sixteen** of them at every start, measured and named in the test's log
[vm]: `asn.type`, `http.use-x-forwarded`, `report.domain`, `resolver.type`,
`resolver.public-suffix.0000`, the three `session.auth.must-match-sender.*`, the
four `signature.rsa-vanwaaijproductions.com.*`, `spam-filter.pyzor.enable`,
`spam-filter.resource`, `webadmin.path` and `webadmin.resource`. **Those warnings
are expected.** What they mean in practice: editing one of those settings in the
web interface appears to work and is undone by the next restart. Change them in
`modules/server/hosting/mail.nix` instead.

**One start is the exception, and it is upstream's.** On the very first start,
while `version.spam-filter` is still missing from the data store, Stalwart fetches
the bundled spam filter resource and merges its keys into the live configuration
with `config.keys.insert(...)` - plain `insert`, not the `or_insert` it uses for
every other database key [src: `crates/common/src/manager/boot.rs`]. So for that
one start the resource overwrites the configuration file for every key it carries
(`spam-filter.*`, `http-lookup.*`, `lookup.*` and `asn.*`). Measured [vm]: the
first start downloads the ASN data this module turns off, and no start after it
does. If you ever drop the `stalwart` database, expect that one download again.

### What this module turns off in the spam filter

Two defaults come from `spam-filter-2.0.5/spam-filter.toml` and Stalwart's own
code rather than from any decision here, and both are off:

- `asn.type` is `"resource"` upstream, which fetches four CSV files from
  `cdn.jsdelivr.net` at every start and again every `asn.expires` (1 day) - 8.6
  MiB measured 2026-11-30, with `asn.max-size` allowing 100 MiB each - and keeps
  the parsed address-to-ASN/country tables in memory, inside a 384 MB `MemoryHigh`
  on a 3.8 GB node. It buys an ASN and country annotation for some spam rules.
  `asn.type = "disable"` [src: `crates/common/src/config/network.rs`].
- `spam-filter.pyzor.enable` defaults to **true** against the host
  `public.pyzor.org` [src: `crates/common/src/config/spamfilter.rs`], which sends
  a SHA-1 digest of the body of every incoming message to a public third party
  over UDP. Off, because that is a decision about customer mail. Turning it back
  on is one line in the module - and note that with it on, a host with no DNS for
  `public.pyzor.org` logs `Configuration build error` at every start [vm].

Everything else in the spam filter stays on: the DNSBLs, SPF/DKIM/DMARC/ARC
verification and the forty-odd `STWT_*` rules.

### Reading the log

`journalctl -u stalwart` on its own is **not enough to debug this service**.
Stalwart's journal tracer sends the detail of an event in fields named `details`,
`reason` and `key` [src: `crates/trc/event-macro/src/lib.rs` makes the names
camelCase, `crates/common/src/telemetry/tracers/journald.rs` sends them], and
journald only accepts field names made of `A-Z`, `0-9` and `_`, so it drops all of
them. What is left is the one-line event description: `Configuration build error`
with no key, `Resource error` with no URL [vm].

So the module also enables Stalwart's console tracer at `warn`
(`tracer.stdout`), which writes the whole line - keys included - to stderr, and
systemd puts that in the journal. Every warning and error therefore appears
twice, once as a bare description and once in full:

```
stalwart[1522]: Resource error
stalwart[1522]: 2026-11-30T15:14:51Z ERROR Resource error (resource.error) \
  details = "Failed to download ASN/Geo data", url = "https://cdn.jsdelivr.net/..."
```

The journal tracer stays because it is the one that maps Stalwart's levels onto
journald priorities, so `journalctl -p err -u stalwart` works and is the first
thing to run after a change. The two tracers have independent levels
[src: `crates/common/src/config/telemetry.rs`]; raise `tracer.stdout.level` to
`info` in the module for a session if you need the per-message traffic in full.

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
  `parse_tcp_acceptors`]. [unverified - the VM test always has a certificate,
  because the ACME store is in place before the first boot; what it does show is
  the other half, that the pair really is the one served on 993]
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

The generation and the signing are measured [vm]: the pre-start script writes the
key once and leaves it alone on every later start (same SHA-256 across three
starts), `mail.dns` is byte-for-byte the base64 of `openssl pkey -pubout` on the
key beside it, and a message submitted on 587 arrives carrying

```
DKIM-Signature: v=1; a=rsa-sha256; s=mail; d=vanwaaijproductions.com;
  c=relaxed/relaxed; h=Subject:To:From:Date:Message-ID; …
```

so the signature name `rsa-<domain>` really is the one Stalwart's default
`auth.dkim.sign` expression looks for, and no further setting is needed. What is
still [unverified] is the `dkim=pass` at the far end: that needs the published
record, which only the owner can create.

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
directory 0.15.5 can take out of a configuration file. That this works as the
live directory - IMAP login, delivery into the principal's INBOX, and the same
mailbox after a restart because the principal keeps the id the data store gave it
- was the single biggest open risk of the design and is now measured [vm]. The
fallback it would have needed (`storage.directory = "internal"` plus a
provisioning step over the management API) is not necessary. Consequences:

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
  All three halves of that are measured [vm]: the runtime copies are `0400` and
  exactly one byte shorter than a 1Password field that ends in a newline, a
  mailbox whose field ends in a newline signs in with the trimmed password, and
  the pre-start script run with an empty credentials directory exits 1 with
  `mail: credential … is missing or empty; refusing to start with an unset
  password` and leaves the running service alone.

The three accounts this module creates for Odoo, Odoo's documented default
addressing for 19.0 (inbound docs):

| Login | Address | What it is |
|---|---|---|
| `catchall` | `catchall@vanwaaijproductions.com` | The reply address Odoo puts on outgoing mail, and the mailbox any declared Odoo alias (below) is delivered to. Odoo fetches it over IMAP. |
| `bounce` | `bounce@vanwaaijproductions.com` | Delivery failures. Odoo fetches it over IMAP. |
| `odoo` | `odoo@vanwaaijproductions.com` | The submission account, for outgoing mail on 587. Nothing reads its mailbox. |

Two details worth knowing:

- **There is no domain-wide catch-all.** Odoo's default addressing does not
  have one: only `catchall@`, `bounce@` and whatever is explicitly declared
  as an alias are addresses of this domain. An address that matches neither a
  mailbox nor an alias is refused at RCPT time with `550 5.1.2 Mailbox does
  not exist.` [src: `crates/smtp/src/inbound/rcpt.rs`, `RcptType::Invalid`].
  Mechanically, Stalwart's own catch-all lookup stays on at its default
  (`session.rcpt.catch-all`): an unmatched address is retried once as
  `@<its domain>` [src: `to_catch_all`/`rcpt` in
  `crates/common/src/addresses.rs`], but since no principal claims that bare
  address either, the retry fails too and the recipient is refused - so
  nothing here has to turn that lookup off, only no principal may ever claim
  the wildcard. Sub-addressing (`name+tag@`) stays on and falls back to
  `name@`, as before.
- Odoo needs to send with envelope senders it does not own, so the `odoo` account
  is exempted from `session.auth.must-match-sender` by login, and nothing else is
  [src: `authenticated_as` is the principal's name,
  `crates/smtp/src/inbound/auth.rs`].

### Adding an Odoo alias

Only needed when the owner creates an alias in Odoo that should be reachable
from the outside (for example `invoices@`, Settings > Technical > Email >
Aliases). Declare it as an `aliases` entry of `catchall`, the mailbox Odoo
reads, in `hosts/servers/hestia.nix`:

```nix
hosting.mail.accounts.catchall.aliases = [ "invoices@vanwaaijproductions.com" ];
```

Apply, and mail to `invoices@` is delivered into the `catchall` mailbox
beside `catchall@` itself. Until this is done for a given alias, mail to it
is refused at RCPT with the same 5xx as any other address nothing claims -
there is no wildcard to catch it.

### Adding a mailbox

Three steps. (The owner's mailboxes, `thijs` and `noreply`, are already declared in
`hosts/servers/hestia.nix`; this is the recipe for the next one.)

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
| Default From Alias | `notifications` | Odoo's default [src], used only as an envelope sender (the `odoo` account is allowed to send as it). It is **not** one of this module's mailboxes or aliases: a reply to `notifications@` is refused at RCPT with a 5xx, same as any address nothing claims. Add `notifications` to `catchall`'s `aliases` first if replies to it should go anywhere. |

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

**`systemctl status stalwart` says `active` before Stalwart is serving.** The unit
is `Type=simple`, so systemd calls it active the moment the process is forked, and
on a first start the process then spends about twenty seconds creating its tables
and importing the spam filter's rules into PostgreSQL before it logs its first
line [vm]. Wait for the ports (step 3), not for the unit.

```sh
# 1. the service is up, and nothing in its log is an error rather than a warning.
# -p err is the real check: it is the priority Stalwart's own error level maps to.
sudo systemctl status stalwart.service
sudo journalctl -u stalwart -b -p err --no-pager
# the full text of every warning and error (the console tracer's copy)
sudo journalctl -u stalwart -b --no-pager | grep -E 'ERROR|WARN'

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
| 1 | `swaks --to catchall@vanwaaijproductions.com --server 127.0.0.1:25` from the host | accepted, and the message appears for the `catchall` account. The RCPT half is [vm] (`250 2.1.5 OK` for this exact address, from loopback and from another machine). The DATA half is **not**, and the VM says why it cannot be: every DNS-dependent check on an unauthenticated session blocks for 15 seconds on a resolver that is not there - measured, SPF-EHLO, SPF-From and DMARC in turn, 277s → 292s → 307s → 322s - so the client gave up before Stalwart answered. On hestia, with a resolver, this is the test to run first |
| 2 | Send from an outside address (a personal Gmail) to `thijs@vanwaaijproductions.com` | accepted on 25 once the MX record exists (slice B2); until then test with port 25 directly. EHLO must be an FQDN - `session.ehlo.reject-non-fqdn` is true on port 25, and a name without a dot is answered `550 5.5.0 Invalid EHLO domain` [src; the VM test hands its client an FQDN EHLO name for exactly this reason, so it never saw the 550] |
| 3 | Send to `nobody-at-all@vanwaaijproductions.com` | **refused** at RCPT, `550 5.1.2 Mailbox does not exist.` - there is no catch-all to land in [vm, from loopback and from another machine] |
| 4 | Submission without TLS: `swaks --server mail…:587 --auth PLAIN` without `--tls` | **refused**, `554 5.7.8 Authentication mechanism not supported` - and note that `AUTH` *is* advertised there, with OAUTHBEARER and XOAUTH2 only [vm] |
| 5 | Submission with STARTTLS and the `odoo` credentials | accepted, `235` [vm] |
| 6 | Submission with a wrong password | refused, `535 5.7.8 Authentication credentials invalid`, and three failures in a row throttle the session [vm for the first, src for the throttle] |
| 7 | Relay attempt: unauthenticated session on 25 with a recipient at another domain | **refused**, `550 5.1.2 Relay not allowed` (no open relay) [vm, from loopback and from another machine] |
| 8 | IMAP: `openssl s_client -connect mail…:993` then `a login catchall <password>` | `a OK` [vm] |
| 9 | Odoo: "Test Connection" on the outgoing server, "Test & Confirm" on both incoming ones | all green [unverified] |
| 10 | Odoo: send an invoice to a Gmail address | arrives, and the headers show `dkim=pass header.d=vanwaaijproductions.com`, `spf=pass` (needs the SPF record, slice B2) [unverified; the `DKIM-Signature: … d=vanwaaijproductions.com; s=mail` header on a submitted message is [vm], the `pass` at the far end is not] |
| 11 | Reply to that invoice mail from Gmail | within 5 minutes the reply is on the invoice in Odoo [unverified] |
| 12 | Send to an address that does not exist at a real domain | the bounce arrives in the `bounce` mailbox and Odoo marks the message failed [unverified] |

Tests 10 to 12 need the relay (Q16) or the port 25 limit lifted, and the DNS
records from slice B2.

What `tests/hestia-mail-vm.nix` already proves, so that a failure of it on hestia
is about hestia and not about the configuration: the configuration parses, and
across four starts of Stalwart the journal holds no configuration parse, build or
macro error and no error-level event at all other than the first start's four ASN
downloads; the `memory` directory serves IMAP on 993 and takes delivery on 587;
the stores are created in PostgreSQL over the unix socket under
`ProtectSystem=strict` (four socket connections of the `stalwart` role, against a
pool limit of 8); an address nothing claims is refused at RCPT with a 5xx, while
an exact address and `+tag` sub-addressing each land in the intended mailbox and
in no other; `must-match-sender` lets only the
`odoo` login use another local address (`501 5.5.4` for anyone else); the DKIM
record beside the key is byte-for-byte the public half of it and submitted mail
carries `DKIM-Signature: … s=mail; d=vanwaaijproductions.com`; no password is in
the rendered configuration and the trailing newline of a 1Password field is
removed; two restarts in a row keep the key and the mailbox; the certificate
export is a no-op when nothing changed and restarts Stalwart exactly once when it
does, with the new pair really served on 993; and from another machine exactly
25, 587 and 993 answer while 8080 and 5432 do not.

Memory, which the module's header asked to have measured: `MemoryPeak` was **38
MiB** against `MemoryHigh=384M` after four starts and six messages [vm]. That is
a floor, not hestia's number - an empty mailstore, no IMAP client holding a
session and no spam-filter model trained - but it is the first evidence that 384M
is the right order of magnitude rather than a guess.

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

  `hosting.mail.outbound25Open` silences that one warning once the owner has
  had Hetzner lift the limit and has checked it from hestia itself - it is
  still `false` in `hosts/servers/hestia.nix` today, so the warning still
  shows. It changes nothing else: with `relay` null, direct delivery to a
  recipient's MX is Stalwart's own default either way, limit lifted or not.

  Two things to know before picking one. Stalwart verifies the relay's
  certificate against **compiled-in webpki roots**, not against the system trust
  store [src: `rustls_client_config` in `crates/utils/src/lib.rs` extends an empty
  `RootCertStore` with `webpki_roots::TLS_SERVER_ROOTS`], so adding a CA to
  hestia's `security.pki.certificateFiles` will *not* make Stalwart trust a relay
  with a private CA - only `queue.route.relay.tls.allow-invalid-certs` would, and
  that throws away the point of requiring STARTTLS on the hop that carries the
  relay credentials. Pick a relay with a publicly trusted certificate. And the
  relay's sender-domain verification has to cover `vanwaaijproductions.com`, or it
  will refuse our envelope senders.

  This is also why the relay is the one thing `tests/hestia-mail-vm.nix` does not
  cover: a VM relay can only have a self-signed certificate, so testing it would
  mean turning off the very check that matters.
- **Backups.** `pg_dump` above is the mechanism; wiring it into restic is a later
  slice.
- **A monitoring probe.** `probePaths` is empty for the mail site, because every
  public path on it answers 403 by design. Watching 25/587/993 is a job for the
  monitoring slice.
