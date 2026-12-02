# hestia: backups and restore

Odoo and the mail server on hestia are backed up every night by restic to a Hetzner
Storage Box, repository `hestia`, with a **sub-account and an SSH key of their own**
(`modules/server/hosting/backup.nix`, on top of `modules/server/backup/restic.nix`).
The homelab's repositories are deliberately out of reach from this host: it is
internet-facing, and a key that can write to a repository can also delete from it.

**A restore is not proven until you have done one.** The procedure below has a rehearsal
that touches nothing live; run it once after the first real backup, and again whenever
Odoo or PostgreSQL is upgraded. What has and has not been exercised is at the bottom.

## What a snapshot holds

`restic-hestia.service` (timer `restic-hestia.timer`, nightly at 03:30 plus up to 10
minutes of random delay):

1. pings Healthchecks `homelab-hestia-backup` `/start`;
2. initialises the repository if it is new, then removes stale locks;
3. runs the dump script (`local.prepare`) into `/var/lib/restic-hestia/prepare`, a
   root-only directory that is emptied first: `pg_dump --format=custom` of **every**
   database this host is told to create - today `odoo.dump` and `stalwart.dump` - taken
   as the `postgres` user over the unix socket, and each dump is then read back in full
   with `pg_restore --file=/dev/null`, so a truncated or corrupted file fails the run
   instead of being snapshotted. (`pg_restore --list` would not do: the table of
   contents is at the start of the archive, so listing a dump cut in half succeeds.
   Measured, see the bottom of this page.)
4. `restic backup --host hestia --tag nix --tag hestia` of that directory, of **Odoo's
   filestore** (`/var/lib/private/odoo/data`: the attachments and generated PDFs that
   are not in the database) and of **Stalwart's DKIM directory**
   (`/var/lib/stalwart/dkim`: the private key the published DNS record belongs to);
5. `forget --prune`: 14 daily, 8 weekly, 12 monthly, then `check --read-data-subset=2%`;
6. pings Healthchecks with the exit status and the log (`ExecStopPost`).

The dumps are written **before** restic reads the filestore, on purpose. An attachment
created in between then exists as a file with no row in the database - which Odoo never
looks at - instead of a row whose file is missing, which it does.

Mail needs nothing else: Stalwart keeps mailboxes, blobs and its search index in
PostgreSQL (`docs/mail.md`), so `stalwart.dump` is the mail server's whole state apart
from that DKIM key.

Not in the backup, on purpose:

| Not backed up | Why |
|---|---|
| `/var/lib/stalwart/tls/`, Traefik's `acme.json` | Let's Encrypt re-issues both within seconds of a fresh host answering on port 80; a backup of private keys for public names is a liability, not an asset. |
| PostgreSQL's data directory | The dumps are the backup. A file copy of a running cluster is not one, and a dump restores across PostgreSQL versions. |
| The Nix store, `/etc` | Rebuilt from the flake. The flake is the configuration backup. |
| Odoo's `admin_passwd`, the mailbox passwords | 1Password (`docs/hestia-odoo-mail-secrets.md`). |

## Secrets (1Password, vault Homelab)

| Item | Field | What |
|---|---|---|
| `storagebox-hestia` | `private key` | SSH key of **this host's** Storage Box sub-account. Not `storagebox-backup`, which is the homelab's. |
| `restic-hestia` | `password` | The repository password. **Losing it loses every backup** - restic cannot be opened without it. It exists only in 1Password. |
| `healthchecks-hestia-backup` | `url` | Ping URL of the `homelab-hestia-backup` check. |

## Look at the backups

`restic-hestia` on PATH is restic with the repository, the password file and the SSH
command already set up:

```sh
sudo restic-hestia snapshots
sudo restic-hestia ls latest | head
sudo restic-hestia stats latest
sudo systemctl start restic-hestia          # a backup right now
journalctl -u restic-hestia -e              # what the last one did
systemctl list-timers restic-hestia         # when the next one is
```

## Rehearse a restore (safe: nothing live is touched)

Do this once after the first real backup. It proves the two things that actually go
wrong: that the repository can be opened at all, and that the dumps inside it are
loadable.

```sh
sudo restic-hestia restore latest --target /var/tmp/hestia-rehearsal
cd /var/tmp/hestia-rehearsal/var/lib/restic-hestia/prepare

# the dumps are readable from end to end, and of the expected size
sudo pg_restore --file=/dev/null odoo.dump && echo "odoo.dump reads back whole"
sudo pg_restore --file=/dev/null stalwart.dump && echo "stalwart.dump reads back whole"
sudo pg_restore --list odoo.dump | head        # what is in it, for a human
ls -l odoo.dump stalwart.dump

# load them into throwaway databases beside the live ones and count what came back
sudo -u postgres createdb rehearsal_odoo
sudo -u postgres pg_restore --dbname=rehearsal_odoo --no-owner --no-privileges --exit-on-error odoo.dump
sudo -u postgres psql -d rehearsal_odoo -c \
  "select count(*) as invoices from account_move where move_type like 'out_%'"
sudo -u postgres psql -d rehearsal_odoo -c "select count(*) from res_partner"
sudo -u postgres psql -d odoo -c "select count(*) from res_partner"      # the same number

sudo -u postgres createdb rehearsal_stalwart
sudo -u postgres pg_restore --dbname=rehearsal_stalwart --no-owner --no-privileges --exit-on-error stalwart.dump
sudo -u postgres psql -d rehearsal_stalwart -c '\dt'                     # Stalwart's tables

# the filestore came back whole
sudo find /var/tmp/hestia-rehearsal/var/lib/private/odoo/data -type f | wc -l
sudo find /var/lib/private/odoo/data -type f | wc -l                     # the same, give or take today's

# and the DKIM key in the backup is the one the DNS record was made from
sudo diff /var/tmp/hestia-rehearsal/var/lib/stalwart/dkim/mail.key /var/lib/stalwart/dkim/mail.key
```

Then clean up - the rehearsal databases are real customer data:

```sh
sudo -u postgres dropdb rehearsal_odoo
sudo -u postgres dropdb rehearsal_stalwart
sudo rm -rf /var/tmp/hestia-rehearsal
```

**Never point Odoo at a rehearsal database.** A restored Odoo that starts in production
mode sends mail from its queue, runs its crons and - the expensive one - can take over
the Peppol connection from the live database, which then has to register again (design
§6, "Hazard"). If a copy ever has to be *started*, neutralise it first
(`odoo neutralize`, or `--load=base --stop-after-init` with the Peppol mode set to
test/demo) and only then let it run.

## Restore Odoo for real

Decide first whether a restore is right at all: everything typed since the snapshot is
lost. Note the snapshot's time and check what was done after it (invoices sent, payments
registered).

```sh
sudo systemctl stop restic-hestia.timer        # no backup run in the middle of this
sudo restic-hestia snapshots                    # pick <id>, or use `latest`
sudo restic-hestia restore <id> --target /var/tmp/hestia-restore
sudo pg_restore --file=/dev/null /var/tmp/hestia-restore/var/lib/restic-hestia/prepare/odoo.dump

sudo systemctl stop odoo
# keep the way back: a dump of what is there now, whatever state it is in
sudo -u postgres pg_dump --format=custom odoo >/var/tmp/odoo-before-restore-$(date +%F-%H%M).dump

sudo -u postgres dropdb odoo
sudo -u postgres createdb --owner=odoo odoo
sudo -u postgres pg_restore --dbname=odoo --exit-on-error \
  /var/tmp/hestia-restore/var/lib/restic-hestia/prepare/odoo.dump

# the filestore has to match the database it belongs to. Keep the owner the live
# directory has: nixpkgs' Odoo module runs the service with DynamicUser, so the uid is
# not something to guess.
owner=$(stat -c %U:%G /var/lib/private/odoo/data)
sudo mv /var/lib/private/odoo/data /var/lib/private/odoo/data-before-restore-$(date +%F)
sudo install -d -o "${owner%:*}" -g "${owner#*:}" -m 0700 /var/lib/private/odoo/data
sudo cp -a /var/tmp/hestia-restore/var/lib/private/odoo/data/. /var/lib/private/odoo/data/
sudo chown -R "$owner" /var/lib/private/odoo/data

sudo systemctl start odoo
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8069/web/login    # 200
sudo systemctl start restic-hestia.timer
```

Then open the portal, check the last invoice you remember, and read
`journalctl -u odoo -e` for missing-attachment errors (which would mean the filestore
and the database are from different snapshots - restore both from the same one).

Delete the two "before-restore" copies once the system is confirmed good, and not
before.

## Restore the mail server for real

```sh
sudo systemctl stop stalwart
sudo -u postgres pg_dump --format=custom stalwart >/var/tmp/stalwart-before-restore-$(date +%F-%H%M).dump
sudo -u postgres dropdb stalwart
sudo -u postgres createdb --owner=stalwart stalwart
sudo -u postgres pg_restore --dbname=stalwart --exit-on-error \
  /var/tmp/hestia-restore/var/lib/restic-hestia/prepare/stalwart.dump

# the DKIM key, if it is the key that is lost rather than the database
sudo install -o stalwart -g stalwart -m 0400 \
  /var/tmp/hestia-restore/var/lib/stalwart/dkim/mail.key /var/lib/stalwart/dkim/mail.key

sudo systemctl start stalwart
journalctl -u stalwart -e
```

The DNS record stays valid as long as that key is the one that is back. If the key is
gone for good, let the module generate a new one (start the service with the directory
empty) and publish the new record, read with `scripts/stalwart-dkim-record.sh`
(`docs/hestia-mail-dns.md`, record 5); mail signed with the old key fails DKIM until the new
record propagates, which with `p=none` is survivable.

## Restore onto a fresh host

The order matters, and most of it is not restic's job:

1. **Install NixOS and apply the flake** (`hosts/servers/hestia.nix`): Hetzner Cloud
   guide for the partitioning, place the opnix token (`sudo opnix token set`), then
   switch. Nothing of Odoo or mail needs the backup to come up.
2. **Let both services start once.** Odoo creates an empty database (`autoInit`),
   Stalwart creates its tables and **generates a new DKIM key**. This is what makes the
   users, the databases and the directories with the right ownership exist.
3. **Set the DNS A records** for `mail` and `odoo` to the new address and wait for
   Traefik to get its certificates (`docs/hestia-mail-dns.md`; the PTR too, in the
   Hetzner console).
4. **Restore**: `restic-hestia restore latest --target /var/tmp/hestia-restore`, then the
   two sections above (stop the service, drop and recreate the database, `pg_restore`,
   copy the filestore, copy the DKIM key over the new one, start).
5. **Re-check the DKIM record.** If the old key was restored, the published record is
   still right; if not, publish the new one.
6. **Peppol**: a restored database takes the Peppol connection over from whatever held
   it, and the old one gets "connection superseded" (design §6). That is the intended
   path for a real move - but it means a restore is not a thing to try twice.
7. The Storage Box sub-account, the repository password and the Healthchecks ping URL
   come from 1Password, so the restore needs **1Password access before it needs
   anything else**. If that is gone too, nothing here helps: keep the
   `restic-hestia` password somewhere a human can reach without a working computer.

## What has actually been exercised

| Step | Status |
|---|---|
| `pg_dump --format=custom` → restic → `restore` → `pg_restore`, with the row counts, a checksum of the rows, the table ownership and the sum of the invoice amounts compared, and the filestore `diff -r`'d | **Run for real** (2026-11-30), against a throwaway PostgreSQL 17.11 cluster and a local restic 0.18.1 repository, with the dump script this module generates (two substitutions: the `setpriv` to `postgres` dropped, because the test ran as one unprivileged user who was the cluster's superuser, and the socket directory pointed at the test cluster). Everything matched. See the slice report for the output. |
| The guard catching a damaged dump | **Run for real**, and it found a bug: `pg_restore --list` accepts a dump cut in half *and* one with a flipped byte (exit 0 both times), because the table of contents is at the front of the archive. The module now runs `pg_restore --file=/dev/null`, which decompresses every block: `end of file` on the truncated dump, `could not uncompress data: incorrect data check` on the corrupted one, exit 1 for both. |
| A dump that cannot be taken at all (database gone) stopping the run before restic | **Run for real**: exit 1, the second dump never happened. |
| The restic round trip over **SFTP to a Storage Box** | **Not run**: the sub-account does not exist yet. The local-repository round trip exercises everything except the SSH transport, which is the shared module's and is in use for the homelab's repositories. |
| The backup unit itself (timer, Healthchecks pings, `forget --prune`) | **Not run on hestia**: the module is not enabled yet. |
| Odoo's filestore restore, the DynamicUser ownership dance | **Not run**: it needs a running Odoo (slice A's VM test is still open). |
| Stalwart's database restore | **Not run**: it needs a Stalwart to restore *into*. One now runs - the mail VM test (`checks.x86_64-linux.hestia-mail-vm`) starts Stalwart against the `stalwart` database for real - but nothing has loaded a dump back into it. |

So: the data path is proven, the plumbing around it is not. The first real backup and one
rehearsal are an exit criterion for this work, not an afterthought
(`docs/hestia-odoo-mail-owner-tasks.md`).
