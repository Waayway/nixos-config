# Orakel on hestia, temporarily

The live Orakel site (hetorakeltheater.nl) runs on hestia while primary-server is
reinstalled. It is the same code and the same images as today. It is started by hand
with docker compose. Nix only provides two things: the container engine and the backup.

When the next version of Orakel is deployed, this whole page goes away.

## What runs where

- Two containers from `docker compose`, in `/var/lib/orakel`: `backend` (port 18080) and
  `frontend` (port 13000). Both listen on 127.0.0.1 only.
- hestia's Traefik sends `hetorakeltheater.nl` to them. The route is one file you copy to
  `/var/lib/traefik/dynamic/`. No rebuild.
- Data: `/var/lib/orakel/data/orakel.db` (SQLite) and `/var/lib/orakel/data/uploads/`.
  The containers run as user id 1000. On hestia that is the user `hestia`. The data is
  owned by it.
- Secrets: `/var/lib/orakel/.env` (mode 600), made from the 1Password item
  `orakel-production`. They are never in git or in the Nix store.
- Backup: hestia's own nightly backup (03:30, its own Storage Box). It copies the
  database with `sqlite3 .backup` and the uploads as files.

## Before you start (once)

1. The pull request is merged and applied to hestia with Lodestar. That gives hestia
   `docker`, `docker-compose` and `sqlite3`. Check: `ssh hestia 'docker --version && docker-compose --version'`.
2. You still have the snapshot folder and `orakel-images.tar.gz` on your laptop.

## Step 1: put the files on hestia (laptop, 5 min)

```sh
cd ~/orakel-primary-backup
SNAP=$(ls -d 2026* | tail -1); echo "$SNAP"

ssh hestia 'sudo install -d -m 0755 /var/lib/orakel \
  && sudo install -d -o 1000 -g 1000 -m 0750 /var/lib/orakel/data /var/lib/orakel/data/uploads'

# the compose file and the Traefik route come from this repo
scp docs/orakel-hestia-temporary/compose.yml hestia:/tmp/compose.yml
scp docs/orakel-hestia-temporary/traefik-orakel.toml hestia:/tmp/traefik-orakel.toml
scp orakel-images.tar.gz "$SNAP"/orakel.db "$SNAP"/uploads.tar "$SNAP"/counts.txt hestia:/tmp/

# the secrets go straight from 1Password to the file; they are never printed
op read "op://Homelab/orakel-production/env" \
  | ssh hestia 'sudo install -m 0600 -o root -g root /dev/stdin /var/lib/orakel/.env'
```

## Step 2: load the images and the data (hestia, 5 min)

```sh
ssh hestia
cd /tmp
gunzip -c orakel-images.tar.gz | sudo docker load
sudo docker images | grep orakel          # expect the two tags from the compose file

sudo install -m 0640 -o 1000 -g 1000 orakel.db /var/lib/orakel/data/orakel.db
sudo tar -xf uploads.tar -C /var/lib/orakel/data
sudo chown -R 1000:1000 /var/lib/orakel/data
sudo install -m 0644 compose.yml /var/lib/orakel/compose.yml

# the data must match the snapshot
sudo -u hestia sqlite3 /var/lib/orakel/data/orakel.db 'PRAGMA integrity_check;'   # ok
sudo -u hestia sqlite3 /var/lib/orakel/data/orakel.db 'select count(*) from ticket;' # 101
cat counts.txt | grep -E '^(ticket|ticket_entry|ticket_voucher|user|showtime)'
```

Do not copy the old `-wal` and `-shm` files. The snapshot has none, on purpose.

## Step 3: start it and test it, before the switch (hestia, 5 min)

```sh
cd /var/lib/orakel
sudo docker-compose up -d
sleep 20; sudo docker-compose ps                       # both "healthy"
curl -s -o /dev/null -w 'backend %{http_code}\n'  http://127.0.0.1:18080/api/health
curl -s -o /dev/null -w 'frontend %{http_code}\n' http://127.0.0.1:13000/

# Traefik route, tested without touching DNS (the certificate is hestia's own, hence -k)
sudo install -m 0644 /tmp/traefik-orakel.toml /var/lib/traefik/dynamic/10-orakel.toml
sleep 5
curl -sk --resolve hetorakeltheater.nl:443:127.0.0.1 -o /dev/null -w 'api %{http_code}\n' https://hetorakeltheater.nl/api/health
curl -sk --resolve hetorakeltheater.nl:443:127.0.0.1 -o /dev/null -w 'site %{http_code}\n' https://hetorakeltheater.nl/
```

All must say 200. If the backend is not healthy: `sudo docker-compose logs backend | tail -30`
and show me the lines (they must hold no secrets; check before you paste).

## Step 4: the switch (10 min)

1. On primary-server, take a final snapshot: `bash primary-backup.sh`, copy it to hestia, and
   redo step 2 for `orakel.db` and `uploads.tar` only. Do this right before the switch,
   so no data is lost. Before you copy the new database over, run
   `cd /var/lib/orakel && sudo docker-compose stop`. Start it again after.
2. Cloudflare: if the SSL mode is "Full (strict)", set it to "Full" for now. Let's Encrypt
   needs a minute to issue the certificate on hestia.
3. Cloudflare: change the A record of `hetorakeltheater.nl` to hestia's IP `157.90.114.18`
   (and the AAAA record, if there is one). Cloudflare proxies it, so this takes effect at once.
4. After 2 minutes: `curl -sI https://hetorakeltheater.nl/ | head -3` must say 200, and
   `ssh hestia 'sudo journalctl -u traefik --since "10 min ago" | grep -i acme | tail'`
   shows the certificate. If there is none: `sudo systemctl restart traefik`.
5. Set Cloudflare back to "Full (strict)".
6. In a browser: open the site, log in as an admin, open one ticket and one upload.

Rollback, any time before you reinstall primary-server: change the Cloudflare record back.
The old site and its data are untouched until the reinstall.

## Step 5: check the backup (hestia, 5 min, the same day)

```sh
sudo systemctl start restic-hestia.service
sudo journalctl -u restic-hestia.service -n 25 --no-pager | grep -iE 'orakel|snapshot|error'
sudo restic-hestia ls latest | grep -E 'orakel\.db|orakel/data/uploads' | head
```

Then a real restore drill into a scratch folder, and an integrity check on what comes out:

```sh
sudo restic-hestia restore latest --target /tmp/orakel-drill --include '*orakel.db'
sudo -u hestia sqlite3 "$(sudo find /tmp/orakel-drill -name orakel.db)" 'PRAGMA integrity_check; select count(*) from ticket;'
sudo rm -r /tmp/orakel-drill
```

Known gap: the Healthchecks ping of hestia's backup still answers HTTP 400, so a missed
backup would not raise an alert. The backup itself works. It is being fixed separately.

## After primary-server is reinstalled (the way back)

1. Run `primary-backup.sh`'s idea in reverse: on hestia, `sudo docker-compose stop`, make a
   snapshot (`sqlite3 .backup` of `orakel.db`, a tar of `uploads/`), copy it to the new server.
2. Start Orakel there, check it, flip the Cloudflare record back.
3. On hestia: `sudo docker-compose down`, delete `/var/lib/traefik/dynamic/10-orakel.toml`.
   Keep `/var/lib/orakel/data` until the new server has its own backup that you have
   restored once. Then remove it, and take the lines marked TEMPORARY out of
   `hosts/servers/hestia.nix`.
4. Staging (two containers on the old server) is not on hestia. It returns with the new server.

## What is not tested yet

- Everything on hestia itself: this repo only proves that the Nix part builds and the
  backup is wired to the right files. The images, the data restore, the Traefik route,
  the Let's Encrypt certificate behind Cloudflare and the payment webhook are first
  tested when you run the steps above.
- Whether `docker-compose` accepts the compose file on hestia's Docker 29 is checked here
  with `docker-compose config`, not by starting it.
