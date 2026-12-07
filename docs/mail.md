# Mail for vanwaaijproductions.com (Stalwart 1.x on hestia)

Operator's manual for `modules/server/hosting/mail.nix`. Design:
`docs/plans/2026-11-30-odoo-mail-peppol-design.md`, port design:
`/var/lib/hermes/workspace/odoo-mail-peppol/plans/stalwart-1x-port-design.md`. Secrets:
`docs/hestia-odoo-mail-secrets.md`. What only the owner can do:
`docs/hestia-odoo-mail-owner-tasks.md`. DNS: `docs/hestia-mail-dns.md`.

Stalwart moved from 0.15.5 (a TOML settings file) to 1.x (`upkgs.stalwart_1`, 1.2.0 here):
there is no settings file any more, only a datastore descriptor (`config.json`) and a
set of database objects reached over JMAP and applied declaratively with
`stalwart-cli apply`. If you have used the 0.15.5 version of this document: there is no
`config.local-keys`/"sixteen warnings" concept any more (nothing is "local" vs
"database" - every setting is a database object), and the DKIM record is no longer a
file to `cat`.

Everything below is **marked** for where it comes from:

- **[src]** read out of the source of the exact version this flake builds (Stalwart
  1.2.0, stalwart-cli 2.0.0, Odoo 19.0.20260104, Traefik 3.7.13). The file is named, so
  it can be checked again after an upgrade.
- **[rehearsal]** measured against a standalone 1.2.0 server (a real PostgreSQL, no
  VM), started and queried directly with `stalwart-cli`, outside any NixOS module -
  fast to iterate on, but not proof the real unit's scripts behave the same way.
- **[e1]** the slice that ported this module, which ran the real module and the real
  unit in a NixOS VM test (`tests/hestia-mail-port-vm.nix`); see its report for the run
  log this document's "what to expect" sections are built from.
- **[unverified]** not proven anywhere. Treat every [unverified] line as the thing to
  check first.

Nothing here has been run **on hestia itself**: the agent has no SSH access to it.

## What runs

```
 internet --25-------> Stalwart     inbound mail for @vanwaaijproductions.com
 internet --587------> Stalwart     submission: authenticated, STARTTLS
 internet --993------> Stalwart     IMAP over TLS (Odoo, and a human client later)
 internet --80/443---> Traefik      ACME for mail.vanwaaijproductions.com; with
                                    webmail (below) an allow-list of exactly the
                                    paths it needs, everything else 403
 Traefik  --8080-----> Stalwart     JMAP, the management API and the web interface,
                                    on 127.0.0.1 only
 Stalwart --5432-----> PostgreSQL   unix socket /run/postgresql, database `stalwart`
 Odoo     --587------> Stalwart     outgoing invoice mail
 Odoo     <--993-----  Stalwart     catchall@ and bounce@, fetched every 5 minutes
```

| Port | Listener | Open to | Why |
|---|---|---|---|
| 25 | `smtp` | the internet | Inbound mail. No authentication; relaying is refused (`MtaStageRcpt.allowRelaying = false`). |
| 587 | `submission` | the internet | Submission. Authentication is required because the port is not 25 (`MtaStageAuth.require`); TLS is STARTTLS, not implicit (`implicitTls = false`). |
| 993 | `imaps` | the internet | IMAP with implicit TLS. There is no plain 143. |
| 8080 | `http` | `127.0.0.1` | JMAP, the management API and the web interface. TLS is off on this listener; Traefik is in front of it. |

Not enabled: 465 (implicit-TLS submission), 143, POP3, ManageSieve - Stalwart's own
`insert_safe_defaults` would add all four (plus 443/8080) on a blank install, which is
exactly the set the module's first-start `NetworkListener` reconcile replaces (see
below). The firewall (`networking.firewall.allowedTCPPorts`, this module's own list,
not an `openFirewall` option - 1.x's nixpkgs module has no such option for this
version) opens exactly 25, 587 and 993.

## How the unit starts

There is no `services.stalwart` any more (it only ever rendered a TOML file; 1.x's
`--config` is a datastore descriptor). The unit is this module's own:

```
ExecStartPre  = the prepare script: secrets, the DKIM key, the two rendered plan files
ExecStart     = stalwart --config=/var/lib/stalwart/config.json      (Type=notify)
ExecStartPost = the apply script: bootstrap, the main plan, a reload, and (with a
                webmail configured) the webmail plan - four `stalwart-cli apply` calls
```

`Type=notify`, not `simple`: the binary calls `sd_notify(READY=1)` once it is actually
serving, so `systemctl status` saying `active` means the HTTP listener already answers
- unlike 0.15.5's `Type=simple`, where `active` only meant "the process forked".

**A from-scratch deploy restarts itself two to four times in the first few seconds, by
design** [src, confirmed by the module header and re-confirmed end to end by the VM run,
e1]:

1. **Attempt 1** fails on purpose: leaving bootstrap mode (next section) and the main
   plan becoming valid is not perfectly atomic, so the very next `stalwart-cli apply`
   can still be told `forbidden: the server is in bootstrap mode`. This only clears on a
   fresh process (a new process reads the now-existing `config.json` and is never in
   bootstrap mode at all), so the apply script does not retry it - it fails the unit and
   lets `Restart=on-failure` give it that fresh process.
2. **Attempt 2** applies the main plan for the first time. Doing so **replaces**
   Stalwart's own default `NetworkListener` set (`smtp:25`, `submissions:465`,
   `imaps:993`, `pop3s:995`, `sieve:4190`, `https:443`, `http:8080` - inserted by
   `insert_safe_defaults` on any start with zero `NetworkListener` objects) with this
   module's real one. That replacement does **not** take live effect on the running
   process [e1, confirmed against a live server: the registry write succeeds but no
   listener-bind event follows] - so the apply script detects it from `apply --json`'s
   own NDJSON (a `"stage":"cleanup"` record for `NetworkListener`) and deliberately
   fails the unit again, for the same `Restart=on-failure` reason as attempt 1.
3. **Attempt 3** reaches `active` with the real listeners actually bound (25, 587, 993,
   loopback 8080 - not the defaults from step 2 any more).
4. If Traefik already has a certificate for `mail.vanwaaijproductions.com` by the time
   this all happens (it should: the DNS record for `mail` has to exist before the first
   apply anyway, see `docs/hestia-mail-dns.md`), `stalwart-tls.service` exports it and
   does its own `systemctl try-restart stalwart.service` - a fourth, independent
   restart, unchanged mechanism from 0.15.5.

All of this is inside `StartLimitBurst=8`/`StartLimitIntervalSec=300` with
`RestartSec=2`, so end to end this is on the order of five to ten seconds, not minutes.
**Every start after the first** only ever does attempt 3's work: the bootstrap apply
fails harmlessly (`config.json` already exists) and the main plan's `upsert`/`reconcile`
operations are no-ops unless something actually changed.

What the journal shows for a from-scratch deploy, and what is **not** expected
[e1, run 3 of the VM test]:

```
# attempt 1 (expected, every fresh deploy):
stalwart[...]: ✗ Update Bootstrap failed ... Forbidden: the server is in bootstrap mode
systemd[1]: stalwart.service: Failed to start Stalwart 1.x mail server...

# attempt 2 (expected, every fresh deploy):
stalwart[...]: mail: NetworkListener's defaults were just replaced; failing this start
  on purpose so Restart=on-failure gives the real listeners a fresh process
systemd[1]: stalwart.service: Failed to start Stalwart 1.x mail server...

# attempt 3: active, with 25/587/993/loopback 8080 bound, nothing else at error level
```

`journalctl -u stalwart -b -p err --no-pager` should show **only** the two
"Failed to start..." lines above (one per deliberate failure) - nothing else at error
level. In particular, the bundled web admin UI's one-time fetch
(`Application.resourceUrl`, default a GitHub release) and the default `DnsResolver`
(`type=system`, reading `/etc/resolv.conf`) both log an error-level event on *every*
start on a host with no internet or no resolver [design, spike] - this should **not**
reproduce on hestia, which has both; if it does, that is a real problem (likely worth
pinning `Application.resourceUrl` to a `file://` path, not yet done - see the module
header, "Not done in this slice"), not expected noise. A unit that is still
`activating`/`auto-restart` or that reaches `failed` outright (not just the two expected
transient failures) after more than a few seconds means something is actually wrong -
read the lines above the last restart, not just the last one.

### Why the unit reloads after every apply

`stalwart-cli apply` only writes registry objects to the database; it does not rebuild
the running process's in-memory `Core` (the session/MTA/listener settings Stalwart
actually consults while serving). Only an explicit reload does that. Found live on
hestia (2026-12-07): a rebuild had already changed `MtaStageRcpt.allowRelaying` in the
database, and the apply step logged success, but the *running* Stalwart kept answering
"Relay not allowed" for a signed-in account - because this unit starts the process
first (it loads whatever `Core` the database held at that moment) and only then applies
the plan; the running process stays one version behind until something restarts it.
The fresh-install path never showed this, because it already restarts anyway (attempt
2 above, the `NetworkListener` cleanup). So the apply script now runs a one-op
`Action.ReloadSettings` plan (its own `stalwart-cli apply` call, `apply-reload.json`)
after the main plan on **every** start, idempotent and cheap; a failure there is only
logged, never fatal - the old `Core` staying in place is better than crash-looping mail
delivery over a reload that cannot apply.

## The plan, and how to read it back

Everything that was a TOML section in 0.15.5 is now a database object, reached over
JMAP by `stalwart-cli` (installed as `upkgs.stalwart-cli`, 2.0.0 - **not** on any
host's `environment.systemPackages` today, see "Open questions" in the report; run it
with `nix run --inputs-from ~/.flake nixpkgs-unstable#stalwart-cli --` from the flake
checkout, or `stalwart-cli` directly once/if a later slice puts it on `PATH`).

**Authenticate without ever putting the password on the command line or in shell
history**: the admin password is already sitting in a root-only runtime file this
module's own unit writes before every start (`/run/stalwart/secrets/mailAdminPassword`,
mode `0400`, owner `stalwart`) - read it into an environment variable, the same way the
unit's own `apply` script does it, and never pass `--password`:

```sh
sudo su -  # or run the next three lines with sudo
export STALWART_URL=http://127.0.0.1:8080
export STALWART_USER=admin
export STALWART_PASSWORD="$(cat /run/stalwart/secrets/mailAdminPassword)"
stalwart-cli query Domain
```

From there:

```sh
stalwart-cli query Domain                       # list, with ids
stalwart-cli get Domain <id>                    # one object, human-readable
stalwart-cli get Domain <id> --json             # one object, as JSON
stalwart-cli query Account                       # every mailbox, id and address (not aliases -
                                                 # get <id> --json for those)
stalwart-cli query NetworkListener               # the real, bound listener set
stalwart-cli snapshot Account --allow-unresolved Domain,PublicKey,Role \
  --output /tmp/snap.ndjson                     # a dump in the same shape `apply` reads -
                                                 # snapshotting a type whose value references
                                                 # another type not in the selection needs
                                                 # --allow-unresolved for each one (checked live:
                                                 # Account alone needs Domain, PublicKey and Role)
```

An account's password is **never** readable back through `stalwart-cli`, with or
without `--include-secrets` (`get` does not even have that flag; `snapshot` does, but
the field is always the literal string `****`, with an explicit warning that "their
values cannot be captured") [rehearsal, checked live against both commands] - stronger
than 0.15.5, which had no API read-back of its password macros either, but also no
notion of "this one field is anonymized on purpose" to begin with.

`query`'s `--where field=value` filter does **not** work on every field - for example
`stalwart-cli query DkimSignature --where selector=mail` is rejected server-side with
`unsupportedFilter: Filter on property selector is not supported or invalid`
[rehearsal, checked live]; list the type and filter the output yourself (`--json | jq
'select(...)'`) when a filter does not work.

`stalwart-cli` with no arguments (and a terminal) opens an interactive console
(`stalwart-cli tui`) - the same commands, without retyping `--url`/`--user` each time
once it is signed in.

## Secrets and the password-strength rule

Every account and the admin password are 1Password items (`docs/hestia-odoo-mail-secrets.md`),
fetched by opnix to a root-only path and handed to the unit as systemd credentials
(`LoadCredential`). The prepare script copies each into `/run/stalwart/secrets/`
(tmpfs, `0400`, rebuilt fresh on every start) with the trailing newline a secret manager
may add stripped - Stalwart compares the file's bytes with the password as typed. A
missing or empty credential makes the prepare script exit 1 before Stalwart even
starts: `mail: credential <name> is missing or empty; refusing to start with an unset
password`.

**`Authentication.minPasswordStrength` is enforced server-side (zxcvbn), on every
account password `apply` submits, including the one-time bootstrap admin.** A weak
password is refused with an error naming the **plan-local key**, never the password
value [rehearsal, checked live]:

```
Account: create failed for `acct-odoo` (operation #2): Invalid properties (invalidProperties)
    Password is too weak. This is a very common password. Add another word or two. Uncommon words are better.
    Property:   secret
```

A 1Password-generated password (long, random, mixed character classes) clears this
easily [rehearsal, checked live with a 20-character random string]; a short hand-typed
one for manual testing might not, and this is the only diagnostic you get for it - the
module adds nothing more. The main plan's apply has no `--continue-on-error`
specifically so this fails the whole unit loudly rather than silently skipping one
account.

One real, narrow regression from 0.15.5 worth knowing: `PasswordCredential.secret` (an
`Account`'s password) is the one secret-shaped field in this plan that is **not** a
`File`/`EnvironmentVariable` pointer - it is a plain string, so the rendered main-plan
file genuinely holds the plaintext password for the few seconds between the prepare
script substituting it in and `apply` reading the file. Mitigated the same way 0.15.5
mitigates its own macro-target files: the file lives only under `/run/stalwart/`
(tmpfs, destroyed with the unit), mode `0400`, rebuilt from a Nix-store *template* that
carries a `@@secret:NAME@@` token until the moment it is substituted.

## The certificate

Traefik owns ports 80 and 443 on hestia, so Stalwart cannot answer an HTTP-01 or
TLS-ALPN-01 challenge itself, and DNS-01 is out because the zone is edited by hand. So:

1. `hosting.mail` declares a public Traefik site for `mail.vanwaaijproductions.com`. A
   `Host(...)` router is what makes Traefik's Let's Encrypt resolver ask for the name at
   all. Every path on it is denied to everyone but loopback (`denyPathPrefixes = [ "/" ]`).
2. Traefik writes the certificate into `/var/lib/traefik/acme.json`.
3. `stalwart-tls.service` reads that file, pulls out the entry whose `domain.main` or
   `domain.sans` is the mail host, base64-decodes the pair into
   `/var/lib/stalwart/tls/{cert.pem,key.pem}` (key `0400`, owned by `stalwart`), and
   restarts Stalwart **only if the content changed**.
4. `stalwart-tls.path` watches `acme.json`, so a renewal triggers the export; the
   service also runs once at boot.

The destination changed with the port, not the mechanism: the pair now feeds a
`Certificate` object's `File`-pointer fields (`certificate`, `privateKey`), reconciled
by the main plan, and `SystemSettings.defaultCertificateId` points the TLS listeners at
it (clients here never send SNI, so without this indirection there would be no default
certificate to offer at all - 1.x supports more than one, unlike 0.15.5's single
`certificate.default.default = true`). `Certificate`'s plan value is the file pointer
(a constant path), not the PEM bytes, so a renewal (same path, new bytes) never shows
up as a registry change - the restart above is what makes the fresh bytes take effect
at all; Stalwart reads a certificate once, at boot, and handles no SIGHUP.

Failure modes (unchanged from 0.15.5's reasoning, only the destination object changed):

- **No A record yet, or ACME failing.** No certificate in Traefik's store, so the
  export writes nothing and Stalwart runs *without* a certificate: port 25 still
  accepts mail in the clear, 587 refuses PLAIN/LOGIN and 993 fails the handshake.
  [unverified on hestia - the port design's rehearsals always had a certificate already
  in place]
- **No entry for the mail host in Traefik's store, or no store at all.** The export
  says so and exits 0, leaving whatever pair is already there in place.
- **A corrupt store.** `jq` fails, so `stalwart-tls.service` fails and shows up in
  `systemctl --failed` - deliberately loud. Stalwart keeps serving the certificate it
  already has.

Check it:

```sh
sudo systemctl status stalwart-tls.service
sudo openssl x509 -in /var/lib/stalwart/tls/cert.pem -noout -subject -enddate
openssl s_client -connect mail.vanwaaijproductions.com:993 -servername mail.vanwaaijproductions.com </dev/null 2>/dev/null | openssl x509 -noout -subject -enddate
```

## DKIM

The key is generated on the host at the first start (never in the Nix store, never in
1Password) and persists in the state directory, so the published record stays valid
across rebuilds - same mechanism and same path as 0.15.5:

- private key: `/var/lib/stalwart/dkim/mail.key`, mode `0400`, owner `stalwart`
  (`mail` is `hosting.mail.dkim.selector`'s default)

**There is no `mail.dns` companion file any more.** The public key is a read-only field
of the `DkimSignature` object (`Domain.dkimManagement = Manual`), so the record is read
back from the running server, not from a file:

```sh
sudo scripts/stalwart-dkim-record.sh        # prints: v=DKIM1; k=rsa; p=<392 base64 chars>
```

which is exactly `stalwart-cli query DkimSignature` (to find the id) then
`stalwart-cli get DkimSignature <id> --json`'s `.publicKey` field, prefixed with
`v=DKIM1; k=rsa; p=` by hand [rehearsal: tested against a standalone 1.2.0 server - the
key it prints is byte-for-byte the public half of the private key beside it, 392
base64 characters, 410 characters with the `v=DKIM1; k=rsa; p=` prefix, same length as
0.15.5's key]. Publish it as a TXT record on `mail._domainkey.vanwaaijproductions.com`
(`docs/hestia-mail-dns.md` has the full record list and how Cloudflare's 255-character
string splitting works for a value this long).

**`Domain.dnsZoneFile` (a read-only field some might expect to just paste) is not used
here, on purpose.** It is a generic BIND-zone *template*, not a reflection of this
domain's actual configuration: checked live [rehearsal] against a server with the real
DKIM key and the real `NetworkListener` set applied, it suggests `v=spf1 a -all` /
`v=spf1 mx -all` for SPF (not the `ip4:157.90.114.18 -all` this design actually needs),
a DMARC policy of `p=reject` with `rua=mailto:postmaster@<domain>` (not the owner's
`p=none`/`thijs@vanwaaijproductions.com` decision), SRV records for services this host
does not run (465, 995, 443-JMAP/CalDAV/CardDAV), and MTA-STS/autoconfig/autodiscover
records before either is wanted - and it stayed **byte-for-byte identical** before and
after the real `NetworkListener` reconcile that replaces the server's defaults, so it is
not even reading this deployment's real listener set. The one part of it that is real
is the DKIM record (which matches the key actually configured) - already covered more
directly by the script above. Full finding: `docs/hestia-mail-dns.md`.

Rotating: change `hosting.mail.dkim.selector`, apply (a new key is generated at the new
path), publish the new record, and remove the old one once nothing signed with it is
still in flight.

## Storage and backups

Unchanged in substance from 0.15.5: all of Stalwart's storage - the data store, the
blob store (message bodies), the full-text index and the lookup store - is the one
PostgreSQL database `stalwart`, owned by the role `stalwart`
(`Bootstrap.dataStore = PostgreSql`, which registers itself as all four backends; 1.x's
own default is RocksDB, not used here). No database password: the socket path trick
(`host` is `/run/postgresql`, a path rather than a host name) makes PostgreSQL's
`local all all peer` rule authenticate it.

```sh
sudo -u postgres pg_dump -Fc stalwart > /var/backup/stalwart.dump
sudo -u postgres psql -c "select pg_size_pretty(pg_database_size('stalwart'))"
```

Connections: Stalwart's pool is 8 (`DataStore.PostgreSql.poolMaxConnections`), Odoo
opens `db_maxconn` (8) per process for `workers + 2` processes, against PostgreSQL's
`max_connections = 64`. The eval check (`tests/hestia-mail.nix`) asserts the three
together, so raising one without the other fails the build. Wiring this into restic is
a later slice; `pg_dump` above is the mechanism today.

## Accounts and the first start

Accounts are declarative, same as 0.15.5 in spirit but **not** the whole truth any
more. Each becomes an `Account` (`User`) of Stalwart's `Internal` directory, matched
and **updated** (`upsert`, on `[name, domainId]`) on every start - not **reconciled**
the way 0.15.5's `memory` directory principals were:

- **Removing an account from `hosting.mail.accounts` stops this module from updating
  it, but does not delete it from Stalwart.** A `reconcile` here would also destroy the
  one-time administrator account the `Internal` directory's own bootstrap creates,
  whose blast radius on the domain it owns was never exercised - deliberate choice, see
  the report's open questions. Delete one by hand: `stalwart-cli query Account` for the
  id, then `stalwart-cli delete Account --ids <id>` [rehearsal, checked live - `delete`
  takes `--ids`, not a positional id, unlike `get`].
- **Accounts cannot be created or given a new password in the web interface** - same
  trade as 0.15.5: no provisioning step, no admin API call, the passwords come from
  1Password, and a change in the web UI would be undone by the next start's `upsert`
  (it is not the live state - this module's declaration is).
- `hosting.mail.accounts.<name>.address` can no longer be set to anything other than
  `"<name>@<domain>"` - 1.x computes `Account.emailAddress` itself, read-only, and the
  module asserts the option still agrees with its own default. Add a different address
  as an `aliases` entry instead.

The three accounts this module creates for Odoo (Odoo's documented default addressing
for 19.0):

| Login | Address | What it is |
|---|---|---|
| `catchall` | `catchall@vanwaaijproductions.com` | The reply address Odoo puts on outgoing mail, and the mailbox any declared Odoo alias (below) is delivered to. Odoo fetches it over IMAP. |
| `bounce` | `bounce@vanwaaijproductions.com` | Delivery failures. Odoo fetches it over IMAP. |
| `odoo` | `odoo@vanwaaijproductions.com` | The submission account, for outgoing mail on 587. Nothing reads its mailbox. |

Plus `hosts/servers/hestia.nix`'s own mailboxes (Q14): `thijs` (the owner's own,
`admin = true`) and `noreply` (a submission-only login for the owner's web apps).

Two details worth knowing, both unchanged from 0.15.5 in effect:

- **There is no domain-wide catch-all.** `Domain.catchAllAddress` is simply absent
  (its default), not set to anything - so an address that matches neither a mailbox nor
  a declared alias is refused at RCPT with `550 5.1.1 Mailbox does not exist.`
  Sub-addressing (`name+tag@`) stays on (`Domain.subAddressing = Enabled`, the default)
  and falls back to `name@`.
- `odoo` needs to send with envelope senders it does not own
  (`sendAsAnyLocalAddress = true`), which exempts its login from
  `MtaStageAuth.mustMatchSender` - the only login exempted.

### Adding an Odoo alias

Only needed when the owner creates an alias in Odoo that should be reachable from the
outside (for example `invoices@`). Declare it as an `aliases` entry of `catchall`, the
mailbox Odoo reads, in `hosts/servers/hestia.nix`:

```nix
hosting.mail.accounts.catchall.aliases = [ "invoices@vanwaaijproductions.com" ];
```

Apply, and mail to `invoices@` is delivered into the `catchall` mailbox beside
`catchall@` itself. Until this is done for a given alias, mail to it is refused at RCPT
with the same 5xx as any other address nothing claims - there is no wildcard to catch
it.

### Adding a mailbox

Three steps:

1. In `hosts/servers/hestia.nix`:

   ```nix
   hosting.mail.accounts.thijs = {
     # address defaults to thijs@<domain>
     aliases = [ "info@vanwaaijproductions.com" ];
     admin = true;                    # may use Stalwart's web interface
   };
   ```

2. Create the 1Password item the module expects:

   ```sh
   op --account KVKXJLIAFVBK5GYLWVS37CJCTE item create --vault Homelab \
     --category login --title stalwart-account-thijs 'password=<generated>'
   ```

   (Another item name goes in `passwordReference`.) A short hand-typed password can be
   refused by the zxcvbn check above - use a generated one.

3. Apply. The account can then sign in on 587 and 993 with the login (`thijs`, not the
   address) and that password.

A send-only address is an `aliases` entry on an account nobody reads, or an alias of an
existing mailbox. There is no "forward only" in this module.

## The bootstrap / recovery administrator

`STALWART_RECOVERY_ADMIN=admin:<password>`, read once at process start, checked
unconditionally on every request for the life of the process - bootstrap mode, normal
mode, it does not matter. This is the structural analogue of 0.15.5's
`authentication.fallback-admin`, **and** it is the one identity that can complete the
one-time `Bootstrap` update on a blank install, because that step needs an
authenticated admin and none exists yet. Password: 1Password item `stalwart-admin`
(`docs/hestia-odoo-mail-secrets.md`). It is how the queue, the logs, the web interface
and every `stalwart-cli` command in this document are reached.

Through an SSH tunnel to the loopback listener, because the public site refuses every
path from the internet:

```sh
ssh -L 8080:127.0.0.1:8080 hestia     # then http://127.0.0.1:8080, log in as admin
```

[unverified] - the web interface has never been opened against this module.

## How Odoo is wired

All Odoo-side values are state in its database, entered once by hand. Menu paths and
field labels below are **[src]**, read out of this flake's Odoo 19. Note that 19 has no
separate `fetchmail` addon: the incoming-mail model lives in `mail`
(`addons/mail/models/fetchmail.py`, `addons/mail/views/fetchmail_views.xml`). Developer
mode has to be on: all three menus carry `groups="base.group_no_one"`.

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

Then "Test Connection". Use the host **name**, not `localhost`: the certificate is
issued for `mail.vanwaaijproductions.com`, and "encryption and validation" checks it.

### Alias domain: Settings > Technical > Email > Alias Domains

[src: action `Alias Domains`, model `mail.alias.domain`]

| Field | Value | Note |
|---|---|---|
| Name | `vanwaaijproductions.com` | |
| Bounce Alias | `bounce` | Odoo's default; gives `bounce@vanwaaijproductions.com`, which is the `bounce` mailbox |
| Catchall Alias | `catchall` | Odoo's default; gives `catchall@vanwaaijproductions.com`, which is the `catchall` mailbox |
| Default From Alias | `notifications` | Odoo's default, used only as an envelope sender (`odoo` is allowed to send as it). Not one of this module's mailboxes or aliases on its own - add it to `catchall`'s `aliases` first if replies to it should go anywhere. |

The company must use this alias domain (`res.company.alias_domain_id`).

### Incoming: Settings > Technical > Email > Incoming Mail Servers

[src: action `Incoming Mail Servers`, model `fetchmail.server`]

Two servers, identical but for the account:

| Field (label) | catchall | bounce |
|---|---|---|
| Name | `Stalwart catchall` | `Stalwart bounce` |
| Server Type | `IMAP Server` | `IMAP Server` |
| Server Name | `mail.vanwaaijproductions.com` | same |
| Port | `993` | `993` |
| SSL/TLS | on | on |
| Username | `catchall` | `bounce` |
| Password | item `stalwart-account-catchall` | item `stalwart-account-bounce` |
| Create a New Record | **empty** | **empty** |
| Keep Attachments | on | on |

"Create a New Record" stays empty on purpose: with it empty each message is routed as
part of an existing conversation by its headers, which is what threads a customer's
reply onto its invoice. Then "Test & Confirm". Creating the first server activates the
cron **"Mail: Fetchmail Service"**, every **5 minutes**.

## The relay and `outbound25Open`

**Not configured today** (owner decision, 2026-12-02): Hetzner lifted the outbound
port 25 limit on hestia (checked from the host itself: a real 220 banner from
`gmail-smtp-in.l.google.com:25`), so `hosting.mail.relay` is `null` and
`hosting.mail.outbound25Open = true` in `hosts/servers/hestia.nix` - Stalwart looks up
the recipient's MX and delivers directly. `relay` stays in the module as a config
fallback: if Gmail or Outlook later junk the mail from this host, set it.

When `relay` is set, every message for a domain that is not local is handed to that
host instead (`MtaRoute.Relay` + `MtaOutboundStrategy` + `MtaTlsStrategy{startTls=Required}`,
on port 587 by default). Two things to know before picking one if it comes to that:

- Stalwart verifies the relay's certificate against **compiled-in webpki roots**, not
  the system trust store - a private CA will not be trusted; pick a relay with a
  publicly trusted certificate.
- The relay's sender-domain verification has to cover `vanwaaijproductions.com`, or it
  refuses this domain's envelope senders.

Not exercised by any VM test, 0.15.5 or 1.x: a VM relay can only have a self-signed
certificate, which would mean turning off the very check that matters to test it.

## Memory

`hosting.mail.memoryHigh` defaults to `256M` (`MemoryHigh` of `stalwart.service`; no
`MemoryMax` - a throttled mail server is slow, a killed one loses sessions).
`OOMScoreAdjust = 200`: between PostgreSQL's `-500` and Odoo's `+500`, so of the two
services on top of the database, Odoo (the one that grows) is reached for first.
Slice E3b measured the cgroup's own `memory.stat` for the first time under 1.x,
with both Applications mounted and an empty mailstore: `anon`+`shmem` (Stalwart's
real, non-reclaimable footprint, excluding file cache) was ~113 MiB, up from
0.15.5's own measured floor of ~38 MiB - the likely growth is the Applications'
resources (Bulwark Lite's bundle, the spam filter), not a leak. `MemoryPeak` looked
much higher and tracked whatever `MemoryHigh` was raised to (384M, then 448M) in
earlier attempts at this same slice - that is `memory.peak` also counting the
Applications' own files as *reclaimable page cache*, which `MemoryHigh` exists to
reclaim under pressure, not a reason to chase with the ceiling. 256M is a little
over double the measured `anon`+`shmem`. Still **not** measured against a real
mailbox in actual use (`docs/hestia-odoo-mail-owner-tasks.md` already has the item
to measure it for real on hestia and feed the number back).

## Webmail

Bulwark Lite (slice E3b, owner decision 2026-12-01/02), served by Stalwart itself as an
`Application`, reachable at `https://mail.vanwaaijproductions.com/webmail` once the DNS
record and the certificate exist. Not a Node process, not a container: the release zip
is fetched into the Nix store at build time (`hosting.mail.bulwark.{version,hash}`) and
mounted from a `file://` path - nothing downloaded by Stalwart at runtime, and sign-in
is the mailbox login and password (no SSO, no `oauthClientId` set).

- **How it is wired.** `tools/mailPlan.nix`'s `mkWebmailPlan` renders an `Application`
  (`upsert`, matched on `urlPrefix` - its own natural key) plus `Action/UpdateApps`
  (`create`, every start - the two-step shape the real install docs require: creating
  the `Application` alone mounts nothing). This is its own plan, applied by its own
  `stalwart-cli apply` call, deliberately never folded into the main one: found live
  (E3b run 1), `Action/UpdateApps` also re-fetches Stalwart's *own* built-in web admin
  UI default (still from GitHub - see "Deliberately missing" below), and a slow or
  failing fetch of that unrelated resource must not crash-loop mail delivery over it, so
  this call's own failure is only logged, never fails the unit.
- **The public surface.** `hosting.traefik.public.sites.mail` is now an allow-list
  (`allowPathPrefixes`, `modules/server/hosting/traefik.nix`) of exactly
  `/webmail`, `/.well-known/jmap`, `/jmap`, `/api/auth` and `/auth` - confirmed against
  the real Bulwark docs (not guessed): `/.well-known/jmap` and `/jmap` are the JMAP
  discovery/session/upload/download endpoints; `/api/auth` and `/auth` (which covers
  `/auth/token` and, on Stalwart 1.x, `/auth/register`) are Stalwart's own sign-in
  endpoints. `auth` and `jmap` are first-path segments Stalwart reserves to itself
  (a bundle can never mount there), so allowing the whole prefix exposes nothing beyond
  Stalwart's own authentication/JMAP surface; `/api` stays denied as a whole (it also
  holds the admin-only management API) except that one named sub-path. Everything else
  on this host still answers 403 for every client but loopback, same as before this
  slice - the allow-list is a hole poked in a default denial, not the other way round.
  A `Content-Security-Policy: frame-ancestors 'none'` and `X-Content-Type-Options:
  nosniff` header is added for the whole site (`responseHeaders`): Stalwart's own
  `Application` mechanism sends neither, and Bulwark's entry document already carries
  its own restrictive CSP meta tag for everything *except* `frame-ancestors` (which a
  `<meta>` element cannot carry at all, per the CSP spec - only an HTTP header can), so
  this header adds exactly that one directive and nothing that could collide with the
  bundle's own policy.
- **Signing in.** The password form goes through Stalwart's own `/api/auth` and
  `/auth/token` endpoints - a real OAuth2 authorization-code+PKCE exchange, not a bare
  credential check (read from the real 1.2.0 source,
  `crates/http/src/auth/oauth/auth.rs`'s `LoginRequest` enum). No `OAuthClient` is
  registered for Bulwark's default client id (`bulwark-webmail`) on this host, since
  there is no SSO requirement - the first real sign-in from a browser needs one of two
  things to actually complete: either create an `OAuthClient` with that id (public
  client, no secret, the redirect URI `https://mail.vanwaaijproductions.com/webmail/`),
  or rely on whatever auto-registration behaviour the real server shows on first use
  (not exercised here - **[unverified]**, open question below).
- **What it cannot do.** No SSO/OIDC (by design - mailbox password only), no push
  notifications, no settings sync across devices, no plugins (S/MIME is a plugin), no
  admin console (Stalwart's own web UI already covers that), no office document editing.
  Licence: **AGPL-3.0-only**, with an additional app-store permission marked
  **provisional** in the upstream LICENSE file pending every earlier contributor's
  consent - irrelevant here (nobody is distributing through an app store), and running
  an unmodified upstream build changes nothing about the obligations plain AGPL-3.0
  already carries.
- **Bumping the pin.** `hosting.mail.bulwark.version`/`.hash`: pick the new release tag
  from `github.com/bulwarkmail/webmail/releases` (tags carry no `v` prefix), download
  `bulwark-lite-stalwart.zip` and its `.sha256` file from that tag, confirm `sha256sum`
  matches the `.sha256` file, convert to SRI (`nix hash convert --hash-algo sha256 --to
  sri <hex>`), and have the owner approve the new hash
  (`docs/hestia-odoo-mail-owner-tasks.md`) before this module is ever applied with it -
  Stalwart itself checks no hash or signature when it reads a `file://` resource.

## What to verify after the first start

In order; stop at the first failure.

```sh
# 1. the unit settled after its deliberate self-restarts (see "How the unit starts"),
#    and nothing else in the log is an error.
sudo systemctl status stalwart.service
sudo journalctl -u stalwart -b -p err --no-pager
# expect exactly the two "Failed to start Stalwart 1.x mail server..." lines from the
# deliberate self-restarts, nothing else

# 2. the secrets arrived and are not empty, and the DKIM key exists
sudo ls -l /run/stalwart/secrets/ /var/lib/stalwart/dkim/ /var/lib/stalwart/tls/

# 3. the real listeners are bound, not insert_safe_defaults' set
ss -ltnp | grep -E ':(25|587|993|8080)\b'
ss -ltnp | grep -E ':(465|995|4190|443)\b'; echo "(expect nothing above this line)"

# 4. the database was created and Stalwart filled it
sudo -u postgres psql -d stalwart -c '\dt' | head

# 5. the certificate is the one Traefik got
sudo openssl x509 -in /var/lib/stalwart/tls/cert.pem -noout -subject -enddate

# 6. the plan really applied: query a few objects back
export STALWART_URL=http://127.0.0.1:8080 STALWART_USER=admin
export STALWART_PASSWORD="$(sudo cat /run/stalwart/secrets/mailAdminPassword)"
stalwart-cli query Domain
stalwart-cli query Account
```

Then the mail itself, same checklist as before (ports and behaviour are unchanged from
0.15.5):

| # | Test | Expected |
|---|---|---|
| 1 | Send from an outside address to `thijs@vanwaaijproductions.com` | accepted on 25 once the MX record exists (`docs/hestia-mail-dns.md`) |
| 2 | Send to `nobody-at-all@vanwaaijproductions.com` | refused at RCPT, `550 5.1.1 Mailbox does not exist.` |
| 3 | Submission without TLS, `AUTH PLAIN` | refused, `554 5.7.8 Authentication mechanism not supported` |
| 4 | Submission with STARTTLS and the `odoo` credentials | accepted |
| 5 | Submission with a wrong password | refused, three failures in a row throttle the session |
| 6 | Relay attempt: unauthenticated session on 25, recipient at another domain | refused, no open relay |
| 7 | IMAP login as `catchall` | `a OK` |
| 8 | Odoo: "Test Connection" / "Test & Confirm" on all three mail servers | all green [unverified] |
| 9 | Odoo: send an invoice to a Gmail address | arrives, headers show `dkim=pass header.d=vanwaaijproductions.com` once the DKIM record is published [unverified] |
| 10 | Reply to that invoice from Gmail | within 5 minutes the reply is on the invoice in Odoo [unverified] |

What `tests/hestia-mail-port-vm.nix` (E1's own VM test) already proved, so a failure of
it on hestia is about hestia and not about the configuration: the three-start sequence
above happens exactly as described; no error-level journal event other than the two
deliberate ones; exactly 25, 587, 993 and loopback 8080 bound, 465/995/4190/443
confirmed absent; IMAP login works and a wrong password is refused; a message submitted
on 587 arrives in the right mailbox; an address nothing claims is refused at RCPT; a
restart keeps the mailbox and the listeners.

## Troubleshooting

| Symptom | Meaning | What to do |
|---|---|---|
| `Forbidden: ... bootstrap mode` once, then settles | Attempt 1 of the deliberate 2-4 start sequence | Nothing - expected on every fresh deploy, see "How the unit starts" |
| `NetworkListener's defaults were just replaced; failing this start on purpose` once, then settles | Attempt 2 of the same sequence | Nothing - expected |
| Unit reaches `failed` / `start-limit-hit` rather than settling within a few restarts | A real failure is repeating past `StartLimitBurst=8` | Read the journal lines **above** the last restart, not just the last one - a weak password, a missing secret and a corrupt ACME store (next three rows) all look like this from the outside |
| `Account: create failed ... Password is too weak` | zxcvbn refused an account's password | Replace the 1Password item's value with a longer generated one; the message names the plan key (`acct-<login>`), never the password |
| `mail: credential <name> is missing or empty; refusing to start with an unset password` | `opnix-secrets` has not fetched that item yet, or the item is empty | Create/fix the 1Password item (`docs/hestia-odoo-mail-secrets.md`); `systemctl status opnix-secrets` |
| `stalwart-tls.service` in `systemctl --failed` | `jq` failed on a corrupt or missing `acme.json` | `journalctl -u stalwart-tls`; Stalwart keeps serving whatever certificate it already had |
| `Resource error` / `Configuration build error` on *every* start, not just the two deliberate ones | The web admin UI fetch or the DNS resolver cannot reach the internet | Not expected on hestia (it has both); if it happens, check hestia's own internet/DNS first, not this module |
| `stalwart-cli: error: error sending request` | The HTTP listener is not answering yet (right after a start), or the wrong `--url` | Wait a few seconds; confirm `ss -ltnp \| grep 8080` is loopback-only and reachable from where you are running the command |
| A changed rule is in the database but not in effect (e.g. relay/recipient policy) | The running process loads settings at start; the unit reloads after apply, but only for the plan it just applied | `systemctl restart stalwart` is the manual equivalent - see "Why the unit reloads after every apply" |
| Every outbound/inbound lookup takes exactly 15s; journal shows `MX record lookup failed`, `Error fetching MTA-STS policy` | The system resolver path is broken (found live on hestia, 2026-12-07: systemd-resolved's stub racing a flapping Tailscale DNS) | Set `hosting.mail.dnsServers` (e.g. `[ "1.1.1.1" "9.9.9.9" ]`); expect a harmless "DNSSEC unavailable, DANE disabled" warning afterwards (`DnsResolver.Custom` does not speak DNSSEC) |

## Deliberately missing

- **Pinning Stalwart's own bundled web admin UI** (`upkgs.stalwart_1.webui` builds a
  `webui.zip` in the right shape for the same `file://` `Application` trick as Bulwark's
  own) the same way, which would stop every start from trying to fetch it from GitHub
  (the module header's own note). Still open because the *existing* `Application`
  object `insert_safe_defaults` inserts for it has an unknown `matchOn` key - finding it
  needs a live `stalwart-cli query Application` against a running server, its own VM
  run, which slice E3b's budget (3-5 runs, spent getting Bulwark itself right) did not
  have room for. hestia has internet, so the fetch itself should succeed quickly there;
  the VM test still whitelists the failure/delay it causes with no network.
- **The rest of the DNS records** (MX, SPF, DMARC, MTA-STS, TLS-RPT, autoconfig):
  `docs/hestia-mail-dns.md` generates the exact list; none of it comes from
  `Domain.dnsZoneFile` (see "DKIM" above for why).
- **The relay**, until the owner needs it (see above). `hosting.mail.outbound25Open`
  silences the "no relay, Hetzner blocks 25" warning once direct sending works; it does
  not change anything Stalwart is given.
- **Backups.** `pg_dump` above is the mechanism; wiring it into restic is a later slice.
- **A monitoring probe beyond the public ports.** `probePaths` is empty for the mail
  site (every public path on it answers 403 by design); watching 25/587/993 is
  `docs/monitoring.md`'s job, already in place.
