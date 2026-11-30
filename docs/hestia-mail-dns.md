# DNS for Odoo and mail on hestia (Cloudflare, by hand)

Every record below is added **by hand by the owner** in Cloudflare's dashboard for the
zone `vanwaaijproductions.com` (`owen.ns.cloudflare.com` / `pola.ns.cloudflare.com`);
nothing in this repo talks to Cloudflare. Check the result with
`scripts/check-hestia-mail-dns.sh` (it needs nothing but `dig`).

Facts this list is built on:

- hestia's public IPv4 is **157.90.114.18** (Hetzner Cloud CX23).
- **hestia has no public IPv6**, so there is **no AAAA record** anywhere below. Do not
  add one: an AAAA that points at an address the host does not answer on makes every
  IPv6-capable sender (Gmail prefers IPv6) time out before it falls back, and a
  receiving server with an AAAA and no reverse DNS for it is rejected outright by
  Google. `docs/hestia-odoo-mail-owner-tasks.md` (slice B1) mentions "plus AAAA if
  hestia's IPv6 address is to be used" - ignore that line until the host really has one.
- The mail host is `mail.vanwaaijproductions.com`, the mail domain
  `vanwaaijproductions.com` (`hosting.mail.hostName` / `.domain` in
  `hosts/servers/hestia.nix`).
- Odoo is `odoo.vanwaaijproductions.com`.

## Read this first: the zone is not empty

Measured on 2026-11-30 from this machine:

```
*.vanwaaijproductions.com.  300  IN  CNAME  server.vanwaaijproductions.com.
server.vanwaaijproductions.com. 587 IN A    46.225.24.182
server.vanwaaijproductions.com.      IN AAAA 2a01:4f8:1c19:1469::
vanwaaijproductions.com.    300  IN  A      188.114.96.0, 188.114.97.0   (Cloudflare proxy)
vanwaaijproductions.com.         IN  MX     -- none --
vanwaaijproductions.com.         IN  TXT    -- none --
```

Three consequences:

1. **A wildcard CNAME already catches every name in the zone.** Today
   `mail.vanwaaijproductions.com`, `odoo.vanwaaijproductions.com`,
   `webmail.…`, `mta-sts.…` and even `_dmarc.…` all resolve, through that wildcard, to
   `46.225.24.182` - another Hetzner machine, not hestia. A wildcard only answers for a
   name that has **no record of its own**, so each explicit record below takes its name
   back; nothing has to be removed from the zone. But until `mail` and `odoo` have their
   own A record, Let's Encrypt's HTTP-01 challenge for them lands on the wrong server
   and Traefik on hestia never gets a certificate. The wildcard's target also has an
   **AAAA**, so today `mail.vanwaaijproductions.com` has an IPv6 address too - one more
   thing that disappears by itself the moment record 1 exists (a name with a record of
   its own is no longer answered by the wildcard, for any type).
2. **There is no MX and no SPF for the domain at all today.** So nothing is being
   broken here; this is a first set-up, not a migration. No old mail has to be moved
   (Q4), and there is no existing SPF record to merge with - which matters, because a
   domain may publish only one.
3. **The apex is proxied** (it answers with Cloudflare addresses). That is fine and
   stays as it is: no mail record points at the apex. Every record below is **DNS only
   (grey cloud)**. An orange cloud on `mail` would break SMTP and IMAP completely
   (Cloudflare's proxy carries HTTP only), and an orange cloud on `odoo` would hide
   hestia's own TLS certificate behind Cloudflare's and break the ACME HTTP-01
   challenge Traefik answers itself.

## The records

TTL: leave Cloudflare's **Auto** (300 s) everywhere. It is short enough to correct a
mistake quickly and nothing here benefits from caching. Proxy status: **DNS only (grey
cloud)** for every row - the column is not offered for MX and TXT.

| # | Name (Cloudflare "Name") | Type | Value | Proxy | Required |
|---|---|---|---|---|---|
| 1 | `mail` | A | `157.90.114.18` | DNS only | yes |
| 2 | `odoo` | A | `157.90.114.18` | DNS only | yes |
| 3 | `@` | MX | `mail.vanwaaijproductions.com` priority **10** | - | yes |
| 4 | `@` | TXT | `v=spf1 ip4:157.90.114.18 -all` | - | yes (see SPF) |
| 5 | `mail._domainkey` | TXT | the value in `/var/lib/stalwart/dkim/mail.dns` on hestia (see DKIM) | - | yes |
| 6 | `_dmarc` | TXT | `v=DMARC1; p=none; rua=mailto:thijs@vanwaaij.com; fo=1` | - | yes |
| 7 | `_smtp._tls` | TXT | `v=TLSRPTv1; rua=mailto:thijs@vanwaaij.com` | - | optional |

And one record in **another zone**, `vanwaaij.com`, which record 6 does not work without:

| # | Zone | Name | Type | Value | Required |
|---|---|---|---|---|---|
| 8 | `vanwaaij.com` | `vanwaaijproductions.com._report._dmarc` | TXT | `v=DMARC1` | yes, with record 6 as written |

Not DNS, but in the same job:

| # | Where | What | Required |
|---|---|---|---|
| 9 | Hetzner Cloud console | reverse DNS (PTR) of `157.90.114.18` = `mail.vanwaaijproductions.com` | yes |
| 10 | Hetzner support | the port 25 limit request (text at the bottom) | yes, for direct sending |

Do **not** add a record for `webmail` yet: no webmail is installed (the owner has not
chosen one), and the wildcard already answers for that name. Same for `autodiscover`
and `autoconfig` - see "Later".

### 1 and 2: the A records

`mail` is what mail reaches the host by (the MX points at it) *and* what Traefik gets
the certificate for that Stalwart then serves on 587 and 993
(`modules/server/hosting/mail.nix` exports it from Traefik's ACME store, see
`docs/mail.md`). `odoo` is the customer portal.

Both must point at `157.90.114.18`. Verify afterwards that they are **A records, not
CNAMEs**: a CNAME in the answer means the wildcard is still doing the work and the
explicit record was not saved (or was saved on the wrong name).

### 3: MX

```
vanwaaijproductions.com.  MX  10  mail.vanwaaijproductions.com.
```

One MX, priority 10. Cloudflare's form wants the name without a trailing dot and the
priority in its own field. A second, lower-priority MX (a backup relay) is deliberately
**not** proposed: a backup MX that cannot be configured to know the valid recipients
collects spam and bounces it back.

Mail for the domain only arrives once this record exists; until then senders fall back
to the apex A record, which is Cloudflare's proxy and refuses port 25.

### 4: SPF

One TXT record at the apex, and the domain may have exactly one. **Two forms, because
the right one depends on Q16 (the outgoing relay):**

- **While Stalwart sends through a relay on port 587** (today, and until Hetzner lifts
  the port 25 limit) the mail leaves from the *relay's* addresses, so the relay's
  include is what makes SPF pass:

  ```
  v=spf1 ip4:157.90.114.18 include:<the relay provider's SPF domain> -all
  ```

  The `include:` term is **unknown until Q16 is answered**. Every provider documents it:
  Mailgun `include:mailgun.org`, Postmark `include:spf.mtasv.net`, Brevo
  `include:spf.brevo.com`, SendGrid `include:sendgrid.net`, Fastmail
  `include:spf.messagingengine.com`, mijn.host/Strato `include:_spf.<their domain>`.
  Take it from the provider's own documentation, not from this list.
  `ip4:157.90.114.18` stays in: it costs nothing and it is already correct for the day
  the relay is dropped.

- **Once hestia sends directly on port 25** (after the limit request), the relay's
  include can go and the record is exactly what the brief decided:

  ```
  v=spf1 ip4:157.90.114.18 -all
  ```

`-all` means "anything else is a forgery, reject it". That is the right end state, and
it is also the setting that bites hardest if the record is incomplete - a forgotten
`include:` makes every message from the relay fail SPF. If mail has to flow on the
first day and Q16's answer is fresh, publish `~all` (softfail) instead for the first
few days, watch the DMARC reports arrive, then change the last term to `-all`. Do not
leave it at `~all` permanently.

SPF counts **10 DNS lookups** maximum; one `include:` plus one `ip4:` is 1.

### 5: DKIM

The module generates the key on the host at the first start (never in the Nix store,
never in 1Password) and writes the finished record value next to it. The selector is
`mail`, i.e. the record's name is `mail._domainkey`, because
`hosting.mail.dkim.selector` defaults to `"mail"`
(`modules/server/hosting/mail.nix`); the key is
`/var/lib/stalwart/dkim/mail.key` and the record value is
`/var/lib/stalwart/dkim/mail.dns` (`${dkimDir}/${cfg.dkim.selector}.{key,dns}` in that
module's pre-start script). Read it on hestia:

```sh
sudo cat /var/lib/stalwart/dkim/mail.dns
```

It prints one line, which is the whole TXT value:

```
v=DKIM1; k=rsa; p=MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEA…
```

Paste it as the value of a TXT record named `mail._domainkey`. For the 2048-bit key the
module generates the value is **410 characters**, which is more than DNS's 255-character
string limit: resolvers concatenate multiple strings into one value, and Cloudflare's
interface does that splitting itself - paste the whole line, do not split it by hand and
do not insert spaces or line breaks. `scripts/check-hestia-mail-dns.sh` compares the
`p=` it finds in DNS with nothing (it cannot see the host's key); to compare for real,
run on hestia:

```sh
diff <(sudo cat /var/lib/stalwart/dkim/mail.dns) \
     <(dig +short TXT mail._domainkey.vanwaaijproductions.com | tr -d '"' | tr -d ' ')
```

(the `tr` is because `dig` prints the concatenated strings with quotes and a space
between them.)

The record can only be added **after the first apply to hestia**, because the key does
not exist before that. Mail still sends without it; it just arrives unsigned, which
with the DMARC policy below (`p=none`) is survivable but not good. Add it the same day.

### 6: DMARC

```
_dmarc.vanwaaijproductions.com.  TXT  "v=DMARC1; p=none; rua=mailto:thijs@vanwaaij.com; fo=1"
```

- `p=none` to start: **report, do not act**. Nothing of this set-up has ever sent a
  message to a real recipient, so a policy that tells the world to reject anything that
  fails would turn a single mistake (a forgotten SPF include, an unsigned path through
  Odoo) into lost invoices.
- `rua=` is where the daily aggregate reports go. `thijs@vanwaaij.com` is a mailbox that
  **exists today** - that zone has Google Workspace MX records (`aspmx.l.google.com`),
  measured 2026-11-30 - which is why it is the address here rather than something at
  `vanwaaijproductions.com`.
- `fo=1` asks for a failure report on any individual failure, not only when both SPF and
  DKIM fail. Low volume domain, so the extra reports are a few per week at most.
- No `ruf=` (forensic reports): almost nobody sends them and they contain message
  content.
- No `sp=`, `adkim=`, `aspf=`: the relaxed defaults are what is wanted, and a record
  that only states its defaults is harder to read.

**The upgrade path** (this is the whole point of `p=none`):

1. Publish `p=none` with the records above and wait for reports. Google and Microsoft
   send one aggregate report per day per domain.
2. After **two weeks** in which every report shows SPF *and* DKIM passing for everything
   you recognise - and nothing you do not recognise - move to
   `p=quarantine; pct=100`. Two weeks is long enough to catch the monthly things
   (invoice runs, a reminder cron).
3. After another two to four weeks on quarantine with clean reports, `p=reject`.
4. Change nothing while something else is moving: a new relay (Q16's answer), the switch
   to direct sending on port 25, or a new sending system (a newsletter tool) each need
   their own two clean weeks before the policy is tightened again.

If a report ever shows a source you do not recognise passing SPF, the SPF record is too
wide (an `include:` that authorises the provider's whole shared pool) - that is a reason
to move to `-all` plus a narrower include, not a reason to delay DMARC.

### 7: TLS-RPT (optional)

```
_smtp._tls.vanwaaijproductions.com.  TXT  "v=TLSRPTv1; rua=mailto:thijs@vanwaaij.com"
```

Asks senders to report failed TLS connections to this domain's MX. Useful exactly once:
the week after the certificate export (`stalwart-tls.service`) is first exercised, when
a silent failure would otherwise only show up as mail that stops arriving. It costs one
report mail per sending domain per day, so add it, read it for a month, and remove it if
it is noise. RFC 8460 defines no external-destination authorisation record, unlike
DMARC's (record 8), so `thijs@vanwaaij.com` needs nothing extra here - if reports never
arrive, that assumption is the first thing to check.

### 8: the DMARC external-destination record

This is the one that gets forgotten. `rua=mailto:thijs@vanwaaij.com` asks senders to
post reports about `vanwaaijproductions.com` to a mailbox in **another** domain, and
RFC 7489 §7.1 makes the reporter verify that the other domain agrees. So in the
`vanwaaij.com` zone:

```
vanwaaijproductions.com._report._dmarc.vanwaaij.com.  TXT  "v=DMARC1"
```

Without it, conforming reporters (Google included) simply send no reports and nothing
says why, which makes the two-week wait in step 2 above impossible to pass.

The alternative is to put the `rua` in the mail domain itself
(`rua=mailto:dmarc@vanwaaijproductions.com`), which needs no authorisation record at
all. It is not the recommendation here because that address does not have a mailbox of
its own: it would land in `catchall@`, which is the mailbox **Odoo fetches over IMAP**
(`docs/mail.md`), so every daily report would appear in Odoo as an incoming message with
a zipped XML attachment. Once Q14 gives the domain a real human mailbox, moving the `rua`
there and dropping record 8 is a fine simplification.

### 9: reverse DNS (PTR), in the Hetzner console

Today:

```
$ dig +short -x 157.90.114.18
static.18.114.90.157.clients.your-server.de.
```

Set it to `mail.vanwaaijproductions.com` (Hetzner Cloud console → the server → Networking
→ the IPv4 address → "Edit reverse DNS"). This is not optional and not cosmetic: Google
and Microsoft both require a sending host's PTR to exist and to resolve forward to the
same address ("full circle"). With the default `*.clients.your-server.de` name, mail is
rejected or spam-filed whatever SPF, DKIM and DMARC say. It matters for direct sending
(after the port 25 limit is lifted); while everything leaves through a relay, the
relay's PTR is what receivers look at - but set it now, it costs one click and there is
no reason to wait.

No IPv6 PTR, because there is no IPv6 address (see the facts at the top).

## Order of operations

1. **Before the first apply:** records 1, 2 (A for `mail` and `odoo`). Traefik needs
   them to get its two certificates on the first start, and the mail module's
   certificate export has nothing to export until Traefik has one.
2. **With them, or any time after:** 3 (MX), 4 (SPF, with the relay's include if Q16 is
   answered), 6 (DMARC), 8 (the `_report._dmarc` record in `vanwaaij.com`), 9 (PTR).
3. **After the first apply**, once `/var/lib/stalwart/dkim/mail.dns` exists: 5 (DKIM).
4. **When you feel like it:** 7 (TLS-RPT).
5. **Then** run `scripts/check-hestia-mail-dns.sh` and expect all-PASS, and send a
   message to a Gmail address and to an Outlook address and read the "show original" /
   "message details" header: `spf=pass`, `dkim=pass`, `dmarc=pass`. That is the
   acceptance test for this document; DNS being correct is not the same as mail being
   accepted.

## Checking it

```sh
scripts/check-hestia-mail-dns.sh                                  # the decided defaults
scripts/check-hestia-mail-dns.sh vanwaaijproductions.com 157.90.114.18 mail
RESOLVER=1.1.1.1 scripts/check-hestia-mail-dns.sh                 # bypass a local resolver
```

One line per check, `PASS` / `FAIL` / `SKIP`, and a non-zero exit as soon as a required
record is wrong. `SKIP` is for the optional ones (TLS-RPT, MTA-STS, autoconfig) and for
checks that cannot run (no `dig`). Run it from anywhere; it reads DNS and nothing else.

## Later (not in this slice)

### MTA-STS

MTA-STS tells senders "my MX is `mail.vanwaaijproductions.com` and you must use
authenticated TLS to reach it", which closes the downgrade attack that TLS-RPT only
reports on. It needs **two DNS records and an HTTPS host**, and that last part is why it
is not in the list above:

```
_mta-sts.vanwaaijproductions.com.  TXT  "v=STSv1; id=20261201000000"
mta-sts.vanwaaijproductions.com.   A    157.90.114.18          (DNS only)
```

plus `https://mta-sts.vanwaaijproductions.com/.well-known/mta-sts.txt`, served with a
valid certificate, holding exactly:

```
version: STSv1
mode: testing
mx: mail.vanwaaijproductions.com
max_age: 86400
```

Smallest design when it is wanted (one commit, no new concepts):

- hestia's Traefik has no static-file provider, so the policy needs something to serve
  it: `services.nginx` with one virtual host on `127.0.0.1:8081` whose root is a store
  directory containing `.well-known/mta-sts.txt` (a `pkgs.writeTextDir`). About 10 MB of
  RSS, which the memory budget can carry.
- one more `hosting.traefik.public.sites.mta-sts` with
  `backend = "http://127.0.0.1:8081"` and `probePaths = [ "/.well-known/mta-sts.txt" ]`,
  so the public probe (slice B2.3) watches the policy and its certificate.
- the two records above, and the `id` **bumped on every change of the policy file**
  (that is what makes senders re-read it) - so the id belongs in the Nix expression, for
  example as the date of the last change.
- `mode: testing` first, for a month, with TLS-RPT (record 7) switched on to see the
  reports. `mode: enforce` is a loaded gun: if the certificate export ever fails,
  Google and Microsoft will **refuse to deliver** rather than fall back, for up to
  `max_age`. Do not enforce until `stalwart-tls.service` has survived one real
  Let's Encrypt renewal.

### autoconfig / autodiscover

Only worth anything once there is a human mailbox (Q14) and a mail client to point at
it. Thunderbird reads
`https://autoconfig.<domain>/mail/config-v1.1.xml`, Outlook reads
`https://autodiscover.<domain>/autodiscover/autodiscover.xml` (and an
`_autodiscover._tcp` SRV record). Both are static files, so they ride along on exactly
the nginx virtual host MTA-STS needs - do the two together or neither. Without them a
client needs the four values from `docs/mail.md` typed in once:
`mail.vanwaaijproductions.com`, IMAP 993 implicit TLS, submission 587 STARTTLS, the
mailbox address as the user name.

## The Hetzner port 25 limit request

Hetzner blocks outbound 25 and 465 on new accounts; measured from hestia on 2026-11-30:
25 and 465 blocked, 587 open (design §3.5). The block is lifted on request once the
account is about a month old and has paid an invoice - the account, not the server, so if
hestia is in the same account as the other machine in this zone (`46.225.24.182`, also a
`your-server.de` address) the age requirement is likely already met (Q17). Until it is
lifted, everything goes through the relay of Q16.

Open a support request in the Hetzner Cloud console (Support → New request) for the
project that holds hestia, and say what the server actually does:

> Subject: Request to lift the outbound SMTP (port 25) limit - server hestia, 157.90.114.18
>
> Hello,
>
> please remove the outbound SMTP limit (ports 25 and 465) for the server `hestia`,
> IPv4 157.90.114.18, in this project.
>
> The server runs the mail service for our own domain `vanwaaijproductions.com`: a
> Stalwart mail server that handles the transactional mail of our invoicing system
> (invoices, payment reminders and their replies, to and from our own customers) and a
> small number of personal mailboxes for the company. The volume is a few dozen messages
> a day at most. We do not send marketing, newsletters or bulk mail, we operate no
> mailing lists, and we never send to addresses that did not contact us or buy from us
> first.
>
> The domain is set up for it: SPF, DKIM (2048-bit, selector `mail`) and DMARC are
> published, the reverse DNS of 157.90.114.18 is set to `mail.vanwaaijproductions.com`,
> and the server only accepts authenticated submission from our own application - it is
> not an open relay. Until this limit is lifted all outgoing mail leaves through an
> authenticated third-party SMTP relay on port 587, which we would like to stop
> depending on.
>
> Thank you,
> Thijs van Waaij

Keep it to that. A request that promises "no spam" without saying what the mail *is*
tends to come back with questions.
