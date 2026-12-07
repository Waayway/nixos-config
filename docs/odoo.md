# Odoo on hestia

Odoo 19 Community, the invoicing system of vanwaaijproductions.com, at
`https://odoo.vanwaaijproductions.com`. Module: `modules/server/hosting/odoo.nix`
(addons and the package in `modules/server/hosting/odoo/addons.nix`). Design and
migration plan: `docs/plans/2026-11-30-odoo-mail-peppol-design.md`. Secrets:
`docs/hestia-odoo-mail-secrets.md`. Owner tasks: `docs/hestia-odoo-mail-owner-tasks.md`.

## What runs

- `odoo.service` (nixpkgs' `services.odoo`, package odoo19 plus python-jose), two
  workers, HTTP on `127.0.0.1:8069` and the gevent/websocket worker on
  `127.0.0.1:8072`. Nothing listens on a public address: hestia's Traefik
  (`hosting.traefik.public.sites.odoo`) terminates TLS, proxies `/websocket` to 8072
  and everything else to 8069, and answers `/web/database*` with 403 for every
  client but the node itself.
- PostgreSQL 17 on the same host, database and role `odoo` (created by nixpkgs'
  module), reached over the unix socket with peer authentication.
- State: `/var/lib/private/odoo/data` (Odoo's filestore; attachments, assets) and
  PostgreSQL's data directory. Both must be in the backup.
- The master password (`admin_passwd`) comes from 1Password through opnix as a
  systemd credential. It is not in the Nix store, and `odoo.service` refuses to
  start without it rather than falling back to Odoo's default.
- Three OCA addons, pinned by commit: `auth_oidc` (the Kanidm login),
  `l10n_nl_tax_statement` (the BTW statement) and `report_xlsx` (which the statement
  depends on). They are available, not installed: install them from Apps once.

## First start

The service creates the database on its first start (`autoInit`, no demo data), so
after an apply `https://odoo.vanwaaijproductions.com/web/login` shows an empty Odoo
whose only user is `admin`. Set the admin password immediately (the password Odoo
asks for at the first login is the master password from 1Password).

Then, in Apps: install **Invoicing** (`account`), the Dutch localisation (`l10n_nl`),
`auth_oidc` and `l10n_nl_tax_statement`. The migration from Odoo Online replaces this
database with a restored dump later (plan, P5 and P6); nothing installed by hand
survives that, so keep it to what is needed to test.

## Signing in with Kanidm

Odoo's own `auth_oauth` only does the implicit flow, which Kanidm refuses, so the
login is the OCA module `auth_oidc` with the authorization code flow and PKCE.

### 1. The client secret

The Kanidm client `odoo` is declared in Nix (`homelab.access.odoo` in the Odoo
module) and created by the provisioning on the identity host. Kanidm generates the
secret; copy it into 1Password once, from a machine with 1Password (Touch ID):

```sh
scripts/kanidm-oauth2-secret.sh odoo        # -> Homelab/kanidm-oauth2-odoo, field credential
```

Odoo keeps its own copy in its database (like Nextcloud, see `docs/identity.md`):
after resetting the secret in Kanidm, update the 1Password item **and** the provider
form below.

### 2. The provider in Odoo

Settings → Users & Companies → OAuth Providers → New (the menu appears once
`auth_oidc` is installed):

| Field | Value |
|---|---|
| Provider name | `vanwaaij.com` |
| Auth Flow | OpenID Connect (authorization code flow) |
| Client ID | `odoo` |
| Client Secret | the value from `Homelab/kanidm-oauth2-odoo` |
| Authentication URL | `https://id.vanwaaij.com/ui/oauth2` |
| Token URL | `https://id.vanwaaij.com/oauth2/token` |
| JWKS URL | `https://id.vanwaaij.com/oauth2/openid/odoo/public_key.jwk` |
| Scope | `openid email profile` |
| Login button label | `Log in with vanwaaij.com` |
| Allowed | yes |
| Validation URL, Token Map | leave empty |

For reference, not entered in Odoo: the issuer is
`https://id.vanwaaij.com/oauth2/openid/odoo`, its discovery document
`https://id.vanwaaij.com/oauth2/openid/odoo/.well-known/openid-configuration`, the
userinfo endpoint `https://id.vanwaaij.com/oauth2/openid/odoo/userinfo`.

**Where these come from:** Kanidm 1.11.2's source (the version the identity host
runs), `server/core/src/https/oauth2.rs` for the routes and
`server/lib/src/idm/oauth2.rs` for what the discovery document puts in each field -
**not** read from the live discovery document, which is not reachable from the
machine this was written on (see the owner task about hestia and Kanidm). Check them
against the real document once hestia can reach Kanidm:

```sh
curl -s https://id.vanwaaij.com/oauth2/openid/odoo/.well-known/openid-configuration | jq
```

PKCE needs no setting: `auth_oidc` always sends `code_challenge_method=S256`, which
is what Kanidm requires. The id_token is signed **RS256**, not Kanidm's usual ES256,
because `auth_oidc` asks python-jose for RS256 and nothing else; that is what
`legacyCrypto = true` on the client does (`tools/accessType.nix`). If the client is
ever recreated without it, the login fails in `_decode_id_token` with a signature
error and the Odoo log says so.

### 3. First login (bootstrap)

`auth_oidc` matches a person on the `sub` claim (Kanidm's account UUID) against the
user's *OAuth User ID*, and refuses the login when no user carries it - Odoo does not
create users from a login here, which is what you want on a public instance. So fill
it in once:

```sh
# the UUID of the person, on the identity host (docs/identity.md has the pattern)
ssh -J pve identity@10.0.10.111
docker exec kanidm /sbin/kanidmd scripting recover-account -c /data/server.toml idm_admin   # prints a password
docker run -i --rm --network host -e KANIDM_URL=https://10.0.10.111:8443 \
  -e KANIDM_ACCEPT_INVALID_CERTS=true --entrypoint /bin/sh kanidm/tools:1.11.2 \
  -c 'KANIDM_PASSWORD=<that password> kanidm login -D idm_admin >/dev/null && kanidm person get thijs -D idm_admin'
```

In Odoo: Settings → Users → the user → tab *OAuth*, set **OAuth Provider** to
`vanwaaij.com` and **OAuth User ID** to that UUID. Then sign out and use the button
on the login page. The same by hand in SQL, if the field is not in the form:

```sh
sudo -u postgres psql odoo -c "update res_users set oauth_provider_id =
  (select id from auth_oauth_provider where name = 'vanwaaij.com'),
  oauth_uid = '<uuid>' where login = 'thijs';"
```

### 4. Turning password login off, and the way back in

Only after a Kanidm login has worked. Odoo Community has no global switch, so:

1. Keep **one break-glass administrator** - the built-in `admin` user - with a long
   password from 1Password and two-factor authentication on it (Preferences →
   Account Security → Enable two-factor authentication; the core module `auth_totp`).
   Do not give it an OAuth User ID.
2. Clear the password of the Kanidm-backed user, so only the button works for it:

   ```sh
   sudo -u postgres psql odoo -c "update res_users set password = null where login = 'thijs';"
   ```

   Reversible: as `admin`, set a new password for that user.
3. Never make the break-glass user the only way in either: the master password from
   1Password plus `odoo` shell access on hestia can always reset a password in SQL.

Kanidm itself has its own break-glass (`recover-account` on the identity host,
`docs/identity.md`, "Emergency logins").

## Day to day

- **Logs:** `journalctl -u odoo -f` on hestia. Odoo logs to the journal.
- **Restart:** `systemctl restart odoo`. It restarts itself on a crash (five times in
  five minutes, then it stays down).
- **Database manager:** off (`list_db = false`) and 403 from the internet. Make
  backups and restores on the host instead:
  `sudo -u postgres pg_dump -Fc odoo > /var/backup/odoo.dump` plus a copy of
  `/var/lib/private/odoo/data`. A restore needs both, or the attachments are gone.
- **Memory:** `MemoryMax` is 2 G and PostgreSQL is protected from the OOM killer
  before Odoo is. The `limit_memory_*` in the module are an estimate of a worker's
  *virtual* memory, not a measurement: check them against `ps -o pid,vsz,rss -C odoo`
  once this runs for real (owner task), because too low a soft limit recycles a
  worker after every request.
- **Upgrades:** nixpkgs' odoo19 moves with the flake; Odoo's own data migrations run
  at `-u` time, so read the release notes and take a dump first. Odoo 20 needs 20.0
  versions of `auth_oidc` and `l10n_nl_tax_statement`, which do not exist yet
  (design, 3.1).
- **PyPDF2:** odoo19 pulls in a library nixpkgs marks insecure; the module permits
  exactly that version, with the reasoning at the place. A nixpkgs bump breaks the
  evaluation on purpose, so the decision gets taken again.

## Oteny community modules

Six modules from `https://github.com/otenycom/otenydoo` (public, branch `main`), a
third repository pinned the same way as the OCA ones, in
`modules/server/hosting/odoo/oteny.nix`. The owner named these six out of the
repository's dozen or so; the others (`oteny_bot`, `riverflow`, `oteny_article`,
`oteny_cloud_filestore`, `oteny_knowledge_sync`, `oteny_backup_trigger`,
`odoo_parallel_tests`) are not packaged. They are available in Odoo's addons path,
not installed - install each from Apps once, same as the OCA addons above.

| Module | What it does |
|---|---|
| `oteny_base` | A shared "Oteny" menu section under Settings › Technical; required by `oteny_oops`. |
| `oteny_audit` | Audit trail: who changed which field, old and new value, on (by default) every model. |
| `oteny_home` | A home screen at `/odoo/home` with every app as an icon, for Odoo Community. |
| `oteny_oops` | The Oops Log: every web-client error dialog saved for a Settings administrator. |
| `oteny_shortcut` | Saved filters ("Favorites") as quick-access buttons on list, kanban and form views. |
| `oteny_color_scheme` | A Theme preference (System/Light/Dark) per user, with a dark colour set. |

`oteny_article` (a tree of HTML articles, replacing Enterprise Knowledge) was not
packaged - the owner named it only as something to look at later, not to install now.

**Licence:** the repository has no `LICENSE` file at the pinned commit; every one of
the six manifests declares `"license": "LGPL-3"`. Treat that declaration, not a
repository-wide licence grant, as what covers these six modules.

**Updating the pin:** `modules/server/hosting/odoo/oteny.nix` has one `rev` for the
whole repository (one `fetchFromGitHub`, six single-module derivations cut from it).
To move it: change `rev`, set `hash` to `lib.fakeHash` (or anything wrong), run `nix
build` and copy the hash Nix reports back, matching what the `hash` field in
`modules/server/hosting/odoo/addons.nix` already does for the OCA pins. The VM test
(`tests/hestia-odoo-vm.nix`, subtest "the six Oteny modules install...") installs all
six into a throwaway database on every run, so a module renamed or removed upstream
fails the build rather than silently dropping out of `addons_path`.

### Security read (2026-12-07, commit `4511937`)

Read for an admin who will install these from Apps on an internet-facing instance;
full detail belongs to whoever reviews a future module bump, not repeated here.

- **No anonymous write path in any of the six.** `oteny_home`, `oteny_shortcut`,
  `oteny_base` and `oteny_audit` have no HTTP controller at all. `oteny_oops`'s one
  route (`/oteny_oops/log`) requires `auth="user"` and further rejects portal/public
  accounts in the handler, so only a signed-in internal user can log a fault.
  `oteny_color_scheme` overrides the stock `/web`, `/odoo` home-page route (already
  `auth="none"` in Odoo itself) only to set a response cookie after calling the
  original handler - it writes nothing.
- No raw SQL built from a variable (every `cr.execute`/`SQL(...)` call in `oteny_audit`
  uses placeholders or `SQL.identifier()` on registry-derived names, never a request
  value), no `eval`/`exec` of anything web-controlled (`oteny_shortcut`'s
  `safe_eval.test_python_expr` only validates syntax, the expression itself runs in
  the browser, never on the server), no outbound network call anywhere in the six.
- `oteny_audit` stores real field **values** (old and new, plus a delete-time snapshot
  of every field), not just metadata - it is, by default, an **opt-out** audit of
  nearly every model in the database (a short deny-list of mail/bus/ui models, or a
  module's own `_oteny_audit_ignore`), with credential-shaped field names redacted but
  ordinary business data (names, addresses, amounts, ...) kept in the clear. Every
  internal user can read the whole log (`base.group_user`, no record rule narrows it),
  which the module's own comments call out as a known trade-off. A daily cron
  (`cleanup_old_audit_logs`) deletes rows past `oteny_audit.retention_days` (default
  **180 days**); the module's own history documents multi-GB tables from this pattern
  on busy databases - one user's invoicing load should stay small, but the retention
  parameter and table size are worth a look after this runs for real.

## Not here yet

Mail (Stalwart, the `ir.mail_server` and fetchmail wiring), Peppol and the backup of
this host are the later slices of the plan. This file grows with them.
