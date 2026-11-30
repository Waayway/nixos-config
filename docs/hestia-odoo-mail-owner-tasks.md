# Owner tasks: Odoo, mail and Peppol on hestia

Things only the owner can do, as a checklist. Tailscale policy, DNS, Hetzner and
1Password are the owner's; the agent writes the task here and carries on. Later
slices append to this file.

## Before `feat/hestia-odoo-mail` is promoted to `stable` and applied to hestia

- [ ] **1Password item `odoo-admin`, field `password`** (a long generated string).
      Without it `opnix-secrets` fails and `odoo.service` refuses to start, by
      design: `docs/hestia-odoo-mail-secrets.md`.
- [ ] **`tag:hestia` in the Tailscale policy's `tagOwners`, owned by `tag:nixos`.**
      Without it hestia cannot (re)join the tailnet with its tag, and opnix's trust
      credential is `tag:nixos` (`AGENTS.md`, Gotchas). This is already true today
      and is not caused by Odoo, but it blocks an apply.
- [ ] **Tailscale grant `tag:hestia` to `svc:id` on tcp:443**, as `tag:prod` has
      (`docs/identity.md` step 5). Odoo talks to Kanidm server to server (token and
      JWKS), so without it the Kanidm login fails - the rest of Odoo works.
- [ ] **Make `id.vanwaaij.com` resolve to the Kanidm Service from hestia** - see
      "Proposal: how hestia reaches Kanidm" below, which needs a decision first.
- [ ] **Cloudflare A record `odoo.vanwaaijproductions.com` to hestia's public IPv4**
      (DNS-only, never proxied: Traefik answers the ACME HTTP-01 challenge on port
      80 itself). Until it exists, Traefik retries the certificate and the site
      serves no valid TLS; nothing else on hestia is affected.
- [ ] Check hestia's Hetzner firewall (if any) lets 80 and 443 in. The NixOS
      firewall opens them with `hosting.traefik.public.enable`.

## After the first apply to hestia

- [ ] Apply to **identity** (VM 111) as well, so Kanidm provisioning creates the
      `odoo` client and the `odoo-users` group.
- [ ] `scripts/kanidm-oauth2-secret.sh odoo` → 1Password item `kanidm-oauth2-odoo`,
      field `credential`.
- [ ] Enter the provider in Odoo once (the exact values, the first-login bootstrap
      and how to switch password login off afterwards: `docs/odoo.md`).
- [ ] Measure what Odoo really uses (`systemctl status odoo`,
      `systemd-cgtop -m`, `ps -o pid,vsz,rss -C odoo`) and feed the numbers back into
      `hosting.odoo.memoryMax` and the `limit_memory_*` of
      `modules/server/hosting/odoo.nix` (their comment says they are an estimate).
      This is also the input for the decision whether orakel can share this host
      (design, section 3.7).

## Proposal: how hestia reaches Kanidm (needs a decision)

Today `id.vanwaaij.com` resolves to the home WAN address from hestia and a
connection times out (design, section 3.6). The working path for a tailnet client is
the router's CoreDNS, which answers each published route's host with its Tailscale
Service address (`modules/server/homelab/router/dns.nix`); the LAN gets the same
through UniFi, and the router's Traefik serves `id.vanwaaij.com` with the
`vanwaaij.com` wildcard certificate, so the name validates over the tailnet
(`docs/identity.md`, "Known limits").

Preferred (owner-side, no change in this repo): in the Tailscale admin console, add
the router's CoreDNS as a **split-DNS nameserver restricted to the search domain
`vanwaaij.com`**. Every tailnet node, hestia included, then resolves
`*.vanwaaij.com` through the router and everything else through its own resolver
(Hetzner's for hestia), which keeps a public-facing host from depending on the home
connection for all of its DNS. Verify on hestia afterwards:

```sh
tailscale dns status
getent hosts id.vanwaaij.com          # expect a 100.x address
curl -sf https://id.vanwaaij.com/status
```

Alternative if a global tailnet nameserver is not wanted: a per-host entry on hestia
(`services.resolved` routing `~vanwaaij.com` to 100.100.100.100, or a
`networking.hosts` line). Not proposed, because a pinned Service address drifts and
it only fixes one host.

Not touched by slice A either way: no networking change outside the Odoo module.
