# Orakel on themis: backups and restore

Production's data lives in two places: the SQLite database and the uploads, both under
`/var/lib/orakel`. Two layers protect it. This page is for the second one. The first is the
Orakel module's own job, and the mirror of this page for hestia is `docs/hestia-restore.md`.

**A restore is not proven until you have done one.** Run the drill below once after the
first real backup, and again after a change to the module's backup or to restic.

## The two layers

| | Hourly snapshots | Nightly off-host copy |
|---|---|---|
| Made by | The Orakel module (`orakel-backup.timer`, as user `orakel`) | `restic-themis.timer`, 03:30 plus up to 10 minutes of random delay |
| What | A copy of `orakel.db` made with SQLite's online backup, checked with `PRAGMA integrity_check`, then renamed to `orakel-<UTC time>.db` | The folder of those snapshots and `/var/lib/orakel/uploads` |
| Where | `/var/lib/orakel-backup` on themis (mode 0700, files 0600) | Hetzner Storage Box sub-account of hestia, repository `restic/themis` |
| Kept | The newest 24, plus the newest of each of the last 14 days | 14 daily, 8 weekly and 12 monthly restic snapshots |
| Protects against | A bad release, a wrong delete, a broken table | Losing the host or the disk |
| Worst case | Up to an hour of data | Up to about a day of data |

restic **never opens the live database.** A file copy of a database that is being written
can be torn; the module's snapshot is the safe copy, and restic only reads the finished
snapshots. The paths come from the module's own units (`hosts/servers/themis.nix`), so a
path the module moves moves the backup with it. A test refuses a host that gives restic the
database or anything of staging's (`tests/themis-orakel.nix`).

Nightly, not hourly, is on purpose. An hourly off-host copy would need an hourly tier in the
retention (it keeps daily, weekly and monthly only) and a longer Healthchecks timeout (the
check expects a ping a day). That is the owner's call.

Not backed up: staging (its data is not worth keeping), Traefik's `acme.json` (Let's
Encrypt issues the certificates again), the Nix store, and the secrets (they are in
1Password).

`restic-themis.service`, in order:

1. pings Healthchecks `homelab-themis-backup` `/start`;
2. makes the repository if it is new, removes stale locks;
3. `restic backup --host themis --tag nix --tag themis` of `/var/lib/orakel-backup` and
   `/var/lib/orakel/uploads`;
4. `forget --prune` (14 daily, 8 weekly, 12 monthly), then `check --read-data-subset=2%`;
5. pings Healthchecks with the exit status and the log. No ping within a day and two hours
   turns the check red.

## Secrets (1Password, vault Homelab)

| Item | Field | What |
|---|---|---|
| `restic-themis` | `password` | The repository password. **Losing it loses every off-host backup.** It exists only in 1Password. |
| `storagebox-hestia` | `private key` | The SSH key of the Storage Box sub-account. Shared with hestia on purpose. |
| `healthchecks-themis-backup` | `url` | The ping URL of the check. |

## Look at the backups

`restic-themis` on PATH is restic with the repository, the password and the SSH command
already set up:

```sh
sudo restic-themis snapshots
sudo restic-themis ls latest | head
sudo restic-themis stats latest
sudo systemctl start restic-themis          # an off-host backup right now
journalctl -u restic-themis -e              # what the last one did
systemctl list-timers 'restic-themis*' 'orakel-backup*'
sudo ls -l /var/lib/orakel-backup           # the hourly snapshots
```

## Drill: restore to a scratch folder (safe, touches nothing live)

This proves the two things that go wrong: the repository can be opened, and the database in
it is whole.

```sh
sudo install -d -m 0700 /var/tmp/themis-drill
sudo restic-themis restore latest --target /var/tmp/themis-drill
d=/var/tmp/themis-drill/var/lib/orakel-backup
sudo ls -l $d                                   # the hourly snapshots, newest last

newest=$(sudo ls -1 $d | sort | tail -n 1)
echo "$newest"                                  # the time in the name: within the hour before 03:30
sudo sqlite3 -readonly "file:$d/$newest?immutable=1" 'PRAGMA integrity_check'     # ok
sudo sqlite3 -readonly "file:$d/$newest?immutable=1" \
  'SELECT namespace, version FROM schema_migrations ORDER BY 1'                     # the ledger

# the uploads came back whole
sudo find /var/tmp/themis-drill/var/lib/orakel/uploads -type f | wc -l
sudo find /var/lib/orakel/uploads -type f | wc -l                # the same, give or take today's

# clean up: it is real customer data
sudo rm -rf /var/tmp/themis-drill
```

Every line must come out as written: `ok`, a ledger with rows, the same number of uploads.
`immutable=1` makes SQLite open the file without creating `-wal` or `-shm` files beside it.
Do not point the program at a drill copy.

## Which restore

| What happened | Take the file from | Go to |
|---|---|---|
| A bad release, a wrong delete, a broken table; the host is fine | `/var/lib/orakel-backup` on themis | "From the hourly snapshots" |
| The folder or the disk is gone, or the host is | The restic repository | "From the off-host copy", "A fresh host" |
| The uploads are lost | The restic repository (the module's snapshots hold no uploads) | "From the off-host copy", with the uploads folder |

Decide first whether a restore is right at all: everything written after the snapshot is
lost (tickets sold, edits). Note the snapshot's time and look at what happened after it.
Payments in Mollie are not rolled back, so a restore after sales needs a look at the
Mollie dashboard (`orakel-ctl reconcile-pending` asks Mollie about every pending payment).

## From the hourly snapshots

`orakel-restore` is the module's restore command. By hand, as root, nothing else starts it.

```sh
sudo systemctl start orakel-backup                       # a snapshot of "now", the way back
ls -l /var/lib/orakel-backup                             # pick <file>
sudo orakel-restore /var/lib/orakel-backup/orakel-<time>.db
```

It stops the backup timer, checks the snapshot (`PRAGMA integrity_check`), stops the
frontend and backend, **moves** the old database and its `-wal` and `-shm` aside to
`/var/lib/orakel-before-restore-<time>`, copies the snapshot in as user `orakel` with mode
0640, starts the backend, waits until `/api/health` answers, starts the frontend and the
timer. Nothing is deleted. If any step fails it says so, and the services stay as they are
with the old files in the "aside" folder.

Then open the site, look at the last thing you remember, and read
`journalctl -u orakel-backend -e`. Delete the "before-restore" folder after a day, when the
site has proved itself, and not before.

## From the off-host copy

```sh
sudo install -d -m 0755 /var/tmp/themis-restore
sudo restic-themis snapshots                              # pick <id>, or use `latest`
sudo restic-themis restore <id> --target /var/tmp/themis-restore
sudo ls -l /var/tmp/themis-restore/var/lib/orakel-backup  # pick the newest <file>

# the database only
sudo orakel-restore /var/tmp/themis-restore/var/lib/orakel-backup/<file>
# the database and the uploads (the uploads are lost too)
sudo orakel-restore /var/tmp/themis-restore/var/lib/orakel-backup/<file> \
  /var/tmp/themis-restore/var/lib/orakel/uploads
```

The command refuses a snapshot that fails its integrity check, and one that the user
`orakel` cannot read. restic gives files back to the owner **by number**. On the same host
that is `orakel`. On a fresh host the number can differ: then

```sh
sudo chown -R orakel:orakel /var/tmp/themis-restore/var
```

and run the command again. With an uploads folder the old `uploads/` is moved aside the
same way and the folder you named is copied in. Afterwards:

```sh
sudo rm -rf /var/tmp/themis-restore
```

## A fresh host

The order matters, and most of it is not restic's job:

1. **Install NixOS and apply the flake** (`docs/themis.md`, "Install"). Place the opnix
   token (`sudo opnix token set`). The 1Password items in `docs/orakel-hosting.md` must
   exist: the secrets are not in the backup.
2. **Let the units start once.** The program creates an empty database and the `orakel`
   user and folders exist. Traefik gets its certificates once the DNS points at the new
   address (`docs/orakel-hosting.md`, "Cloudflare").
3. **Restore** with the section above, database and uploads.
4. Check the site, the monitor's probe and the Healthchecks check.
5. Never start a second copy of production's data somewhere else with the scheduler on:
   it sends reminders and talks to Mollie about real payments.

The Storage Box key, the repository password and the ping URL come from 1Password, so the
restore needs **1Password access before anything else**. If that is gone too, nothing here
helps: keep the `restic-themis` password where a human can reach it without a working
computer.

## What has been exercised

| Step | Status |
|---|---|
| The module's snapshot and restore scripts (checked copy, pruning, the restore with its refusals) | Tested in the Orakel repository (`nix/orakel-backup-test.sh`, `nix/orakel-restore-test.sh`). |
| That restic is given the snapshot folder and the uploads from the module's units, never the live database or staging | **Checked at evaluation** (`tests/themis-orakel.nix`), with a failing twin for each. |
| A real `restic-themis` run, over SFTP to the Storage Box | **Not run**: themis is not deployed with this change yet. |
| The drill above, on a real snapshot | **Not run**. It is an exit criterion of the first deploy. |
| `orakel-restore` from a restic-restored folder (the ownership step on a fresh host) | **Not run**. The `chown` step is a guess from how restic restores ownership. |
