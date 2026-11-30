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

## Slice B and later: mail, Peppol, backups

Added by the slices that introduce them (Stalwart's admin password, the outgoing
relay's credentials, the Hetzner Storage Box sub-account for hestia's restic
repository). Keep the table above and this section in one file so there is a single
list to work from.
