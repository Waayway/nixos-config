# Secrets for Odoo, mail and Peppol on hestia

Every secret on a server is an opnix reference `op://Homelab/<item>/<field>` to the
1Password vault **Homelab** (`AGENTS.md`, "Secrets (opnix)"). The item names are the
contract between this repo and the vault: the repo names them, **the owner creates
them**, and a secret value never goes into the repo or the Nix store.

Create an item with the CLI (from a machine with 1Password):

```sh
op --account KVKXJLIAFVBK5GYLWVS37CJCTE item create --vault Homelab \
  --category login --title odoo-admin 'password=<generated>'
```

Until an item exists, `opnix-secrets` on hestia fails (exit 4) and the services that
need it do not start; the rest of the generation is active. So create the items
**before** promoting this branch to `stable`
(`docs/hestia-odoo-mail-owner-tasks.md`).

## Slice A: Odoo

| Item | Field | What it is | Who creates it | Read by |
|---|---|---|---|---|
| `odoo-admin` | `password` | Odoo's master password (`admin_passwd`): guards the database manager and database operations. A long generated string; nobody types it. | Owner, before the first apply | `odoo.service` (as a systemd credential, `modules/server/hosting/odoo.nix`) |
| `kanidm-oauth2-odoo` | `credential` | The Kanidm OAuth2 client secret of the `odoo` client. Kanidm generates it; `scripts/kanidm-oauth2-secret.sh odoo` copies it into this item. | Owner, after the `odoo` client exists in Kanidm | Nothing on hestia: the value is typed into Odoo's provider form once and then lives in Odoo's database (`docs/odoo.md`) |

Odoo's own copy of the client secret is state in its database, like Nextcloud's
(`docs/identity.md`, "Where the secret lives, per consumer"). After resetting the
client secret in Kanidm, update the 1Password item **and** Odoo's provider form.

## Slice B1: mail (Stalwart)

Every item here is a **password only**; nothing else about the mail server is secret.
Create them all before promoting this branch: without one of them `opnix-secrets`
fails and `stalwart.service` refuses to start (the pre-start script exits 1 rather
than letting an account keep an empty password).

**Password strength:** every mailbox account's password is checked server-side
(zxcvbn) the moment the module applies it - a weak one is refused with an error naming
the account, never the value (`docs/mail.md`, "Secrets and the password-strength
rule"). A 1Password-generated password clears it; a short hand-typed one for manual
testing might not. The one item this does **not** apply to is `stalwart-admin` below:
it authenticates through `STALWART_RECOVERY_ADMIN`, a separate, unconditional check
that never goes through account validation at all (checked live against a standalone
server: a bootstrap completed with the literal password `password123`, which the
same server refuses outright for a mailbox account) - 1Password's own generation is
what keeps it strong here, not the server.

| Item | Field | What it is | Who creates it | Read by |
|---|---|---|---|---|
| `stalwart-admin` | `password` | Stalwart's recovery administrator (login `admin`, via `STALWART_RECOVERY_ADMIN`): the unconditional identity that completes the one-time setup on a blank install **and** the fallback administrator afterwards - how the queue, the logs and the web interface are reached when no mailbox can sign in. The same one identity, both roles. Long and generated; nobody types it except in those situations. | Owner, before the first apply | `stalwart.service` (systemd credential `mailAdminPassword`) |
| `stalwart-account-catchall` | `password` | Password of the `catchall@vanwaaijproductions.com` mailbox - Odoo's reply address, and where a declared Odoo alias (e.g. `invoices@`) is delivered. No domain-wide catch-all: an address nothing claims is refused, not delivered here. Odoo signs in with it over IMAP. | Owner, before the first apply | `stalwart.service` (`mailAccountCatchall`), and typed into Odoo once |
| `stalwart-account-bounce` | `password` | Password of the `bounce@vanwaaijproductions.com` mailbox (delivery failures). Odoo signs in with it over IMAP. | Owner, before the first apply | `stalwart.service` (`mailAccountBounce`), and typed into Odoo once |
| `stalwart-account-odoo` | `password` | Password of the `odoo@vanwaaijproductions.com` submission account, which Odoo authenticates with on port 587. Nothing reads its mailbox. | Owner, before the first apply | `stalwart.service` (`mailAccountOdoo`), and typed into Odoo once |
| `stalwart-account-thijs` | `password` | Password of the `thijs@vanwaaijproductions.com` mailbox (the owner's own). Mail clients and webmail sign in with the login `thijs`. | Owner, before the first apply | `stalwart.service` (`mailAccountThijs`) |
| `stalwart-account-noreply` | `password` | Password of the `noreply@vanwaaijproductions.com` submission login for the owner's web apps (587, STARTTLS, login `noreply`). Nobody reads its mailbox. | Owner, before the first apply | `stalwart.service` (`mailAccountNoreply`), and each web app's SMTP settings |
| `stalwart-relay` | `password` | Password of the outgoing relay account (owner decision Q16). **Only needed once `hosting.mail.relay` is set**; until then the item may not exist. | Owner, when the relay is chosen | `stalwart.service` (`mailRelayPassword`) |

```sh
op --account KVKXJLIAFVBK5GYLWVS37CJCTE item create --vault Homelab \
  --category login --title stalwart-admin 'password=<generated>'
# ... and the same for stalwart-account-catchall, -bounce, -odoo
```

A mailbox added later (owner decision Q14) brings one more item with it: the option
`hosting.mail.accounts.<login>` defaults to `op://Homelab/stalwart-account-<login>/password`,
so the item name follows the login name. `docs/mail.md` has the steps.

Three things are deliberately **not** secrets:

- The **database password**: there is none. Stalwart reaches PostgreSQL over the unix
  socket `/run/postgresql` as the `stalwart` user, which PostgreSQL authenticates with
  its `local all all peer` rule.
- The **relay's user name**: it is `hosting.mail.relay.username` in the host file, like
  any other address.
- The **DKIM key**: generated on the host at the first start (`/var/lib/stalwart/dkim/`),
  never in 1Password and never in the Nix store. Its *public* half is a DNS record;
  `docs/mail.md` says how to read it out.

## Slice B2: backups (restic to a Storage Box sub-account of hestia's own)

These three only matter once `hosting.backup.enable` is set in
`hosts/servers/hestia.nix` (it is commented out: the sub-account does not exist yet).
The module configures nothing at all without the Storage Box values, so a missing item
here cannot break a switch - but a backup that cannot authenticate fails every night
and the Healthchecks check goes down, which is the intended way to find out.

| Item | Field | What it is | Who creates it | Read by |
|---|---|---|---|---|
| `storagebox-hestia` | `private key` | SSH private key of **hestia's own** Storage Box sub-account, in OpenSSH format (the reference asks for `?ssh-format=openssh`). A different key from the homelab's `storagebox-backup` on purpose: hestia is internet-facing, and a key that can write to a repository can delete from it. | Owner, with the sub-account | `restic-hestia.service` (`modules/server/backup/restic.nix`, secret `storageBoxKey`) |
| `restic-hestia` | `password` | The restic repository password. **Losing it loses every backup**: restic cannot open a repository without it, and there is no recovery. It must exist nowhere but 1Password - not in the repo, not in the Nix store, and ideally also on paper somewhere, because a restore needs it *before* anything else works. | Owner, before the first backup | `restic-hestia.service` (secret `resticHestia`) |
| `healthchecks-hestia-backup` | `url` | Ping URL of the Healthchecks check `homelab-hestia-backup`, i.e. `https://hc-ping.com/<ping key>/homelab-hestia-backup` (the ping key is in `healthchecks-ping-key`). The backup run pings `/start` and then its exit status with the log. | Owner, after the check exists | `restic-hestia.service` (secret `healthchecksUrl`) |

```sh
op --account KVKXJLIAFVBK5GYLWVS37CJCTE item create --vault Homelab \
  --category login --title restic-hestia 'password=<a long generated string>'
# the SSH key: create the item from the private key the sub-account was given
# the ping URL: Healthchecks shows it on the check's page after the monitor has synced it
```

The Storage Box **user name, host name and SSH host key are not secrets** and live in
`hosts/servers/hestia.nix` (`hosting.backup.storageBox`), like the homelab's do in
`modules/server/backup/homelab.nix`.

## Slice B2 and later: Peppol

Added by the slices that introduce them. Keep the tables above and this section in one
file so there is a single list to work from.
