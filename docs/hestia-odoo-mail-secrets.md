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

| Item | Field | What it is | Who creates it | Read by |
|---|---|---|---|---|
| `stalwart-admin` | `password` | Stalwart's fallback administrator (login `admin`): how the queue, the logs and the web interface are reached when no mailbox can sign in. Long and generated; nobody types it except in that situation. | Owner, before the first apply | `stalwart.service` (systemd credential `mailAdminPassword`) |
| `stalwart-account-catchall` | `password` | Password of the `catchall@vanwaaijproductions.com` mailbox, which also receives every address of the domain that no other mailbox claims. Odoo signs in with it over IMAP. | Owner, before the first apply | `stalwart.service` (`mailAccountCatchall`), and typed into Odoo once |
| `stalwart-account-bounce` | `password` | Password of the `bounce@vanwaaijproductions.com` mailbox (delivery failures). Odoo signs in with it over IMAP. | Owner, before the first apply | `stalwart.service` (`mailAccountBounce`), and typed into Odoo once |
| `stalwart-account-odoo` | `password` | Password of the `odoo@vanwaaijproductions.com` submission account, which Odoo authenticates with on port 587. Nothing reads its mailbox. | Owner, before the first apply | `stalwart.service` (`mailAccountOdoo`), and typed into Odoo once |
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

## Slice B2 and later: Peppol, backups

Added by the slices that introduce them (the Hetzner Storage Box sub-account for
hestia's restic repository). Keep the tables above and this section in one file so
there is a single list to work from.
