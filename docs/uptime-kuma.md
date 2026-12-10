# Owner tasks: Uptime Kuma

Things only the owner can do, as a checklist. Tailscale policy and Discord are the
owner's; the agent writes the task here and carries on. What this PR wires:
`docs/monitoring.md`, "Uptime Kuma".

## Before `feat/uptime-kuma` is promoted to `stable` and applied

- [ ] **Create the new Discord webhook** (not the existing "Raika" one Healthchecks
      uses) in the homelab alerts channel; note its URL. Paste it into each Kuma's
      Settings → Notifications once that instance is up (step below) - there is no
      opnix item for it unless you want it reproducible across a reinstall, in which
      case add one (`op://Homelab/kuma-discord-webhook/credential`, vault Homelab) and
      paste from there instead.
- [ ] **Tailscale policy edits** (API, `op://Homelab/tailscale-policy-authkey`,
      `docs/lodestar.md` "Tailscale policy"). Model: hestia advertises its own
      Services (`docs/lodestar.md` "hestia additions", `svc:hestia-whoami`); the
      monitor's is published by the router, like Grafana's (`docs/lodestar.md`
      "Monitoring additions", `svc:grafana`).
      - [ ] Service `hestia-kuma` in the Services grant, **auto-approved for
            `tag:hestia`** (not `tag:router` - hestia hosts its own Services).
      - [ ] Service `kuma-monitor` in the Services grant, **auto-approved for
            `tag:router`**.
      - [ ] Grant `tag:monitor` → `svc:hestia-kuma` tcp:443 (the monitor's Kuma
            cross-watches hestia's).
      - [ ] Grant `tag:hestia` → `svc:kuma-monitor` tcp:443 (hestia's Kuma
            cross-watches the monitor's).
      - [ ] Whoever browses each UI by hand (your own admin devices) can already
            reach it under an existing grant - confirm, or add one, before relying on
            either UI.
      - [ ] **A Service must exist in the policy *before* the host that advertises it
            is applied** (`docs/homelab.md` finding 22): apply first, policy second,
            and the host still comes up, but the Service stays unadvertised (not in
            Tailscale's CapMap for it - seen with the WhenTo Service, `docs/lodestar.md`
            "WhenTo additions") until you add the entry and, on the advertising host,
            run `tailscale serve drain svc:X` then `tailscale serve advertise svc:X`
            again (both already happen automatically through
            `services.tailscale.serve`, but need re-running by hand once after a
            policy edit that happens after the apply).
      - [ ] **Do not promote this to `stable` until you say the policy is done** -
            applying with the Services or grants missing does not fail the switch (see
            above), it just leaves one or both UIs unreachable, silently.
- [ ] Check hestia's and the monitor's own view of the tailnet after applying
      (`tailscale status`) - the Services should show as advertised once the policy
      and the `drain`/`advertise` dance are both done.

## After the first apply (both instances up)

- [ ] **First admin user, on both Kumas** - the setup wizard blocks on it at first
      boot. hestia: `https://hestia-kuma.tail41ca60.ts.net/`. The monitor:
      `https://kuma-monitor.vanwaaij.com`.
- [ ] Paste the Discord webhook URL into each instance's Settings → Notifications
      (the step above's URL), test it once from there.
- [ ] Create the two cross-watch monitors by hand: on the monitor's Kuma, an
      HTTP(s) monitor against `https://hestia-kuma.tail41ca60.ts.net/`; on hestia's,
      one against `https://kuma-monitor.vanwaaij.com`. Both public by default (no
      login needed for a status page) - a short interval (around a minute) with a
      couple of retries keeps a single blip from paging while still catching a real
      outage within a few minutes.
- [ ] Nothing else is wired by this PR - no push monitors, no Grafana or TrueNAS
      contact point, no watchdog. Those are later PRs (`docs/monitoring.md`).
