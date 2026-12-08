# Plan v2: olympus, a private deployed repo that uses nixos-config

Status: DRAFT v2. Nothing is built. Written 2026-12-08.

Changed since v1 (v1 is in the git history of this branch): the direction is turned
around. v1 made nixos-config depend on olympus. v2 makes olympus depend on nixos-config,
and Lodestar manages more than one repo. Q1 to Q3 are unchanged; Q4 to Q7 are new.

## 1. Summary

This repo is public. It shows the layout of the homelab and of the two Hetzner servers
that carry client and business services: hestia (mail, Odoo) and themis (client sites,
Orakel first). None of it is a secret. A pattern scan of the git history found no
credential. But it is a map, and the hosting side touches clients.

Decision (owner, 2026-12-08): `vanWaaijProductions/olympus` is a **private repo that is
deployed by itself**. It holds the hosting hosts, their docs, tests and scripts. It takes
the parts it needs from nixos-config (the shell, the users, the monitoring agent, the
Tailscale and opnix wiring) as a flake input. **Lodestar learns to manage several git
repos**, so hestia and themis follow olympus and the rest follows nixos-config.

What this does not do: it does not remove anything from the git history. What was
published stays published. It stops new detail from going out. Also note that part of
the detail is public by nature: the public IP and the client domains are in DNS and in
certificate logs.

## 2. Decisions already made

| Decision | Answer |
|---|---|
| Direction | olympus depends on nixos-config, not the other way round |
| Name and place | `vanWaaijProductions/olympus`, private |
| Lodestar | Supports several repos (a repo per host) |

## 3. How it works

```
  nixos-config (public)            olympus (private)
  ---------------------            -----------------
  exports: mkSystem,               flake.nix
           discoverHosts   <------   input nixos-config
  modules/ (generic code)          hosts/servers/hestia.nix
  hosts/  (homelab, laptops)       hosts/servers/themis.nix
  tools/                           tests/  docs/  scripts/

  Lodestar (on nixos-manager)
    repo "nixos-config"  -> homelab hosts, laptops, Macs
    repo "olympus"       -> hestia, themis
```

- nixos-config adds two outputs: `mkSystem` and `discoverHosts`. The host files in
  olympus keep exactly the format they have today.
- olympus has a small `flake.nix`: it reads `./hosts` with `discoverHosts` and builds
  every host with `mkSystem`. nixpkgs and every other input come from nixos-config, so
  there is one pin.
- `modules/system.nix` still imports every module on every host, so olympus gets the
  same modules (shell, users, monitoring agent, Tailscale, opnix, Lodestar agent).
- Only hestia and themis (and the builders that build them) have to read olympus. The
  other ten NixOS hosts (two of them a laptop and a desktop) and the two Macs never touch
  it.

## 4. v1 against v2

| | v1: nixos-config takes olympus | v2: olympus takes nixos-config |
|---|---|---|
| Public repo evaluates alone | No | Yes |
| Who needs the private token | Every server, laptop, Mac | hestia, themis, their builders |
| Lodestar change | None | Several repos (large) |
| Monitor, router, access checks | See all hosts | Cannot see olympus hosts (section 6) |
| Rollout risk | One bad token breaks every host | A failure stays inside olympus |
| A hosting change | Commit in olympus, then lock bump here | Commit in olympus, then lock bump there |
| Public flake for others | Cannot be built | Can be built, shared parts are reusable |

v2 costs more work (Lodestar, the aggregators) and gives a cleaner result.

## 5. What moves, what stays, what is cleaned

**Moves to olympus** (fresh history; removed here in the same PR as the move):

- `hosts/servers/hestia.nix`, `hosts/servers/themis.nix`
- `docs/hestia-*.md`, `docs/orakel-hestia-temporary.md` and its folder, `docs/themis.md`,
  `docs/mail.md`, `docs/odoo.md`
- `docs/plans/2026-11-30-odoo-mail-peppol-design.md` and this plan. The hosting platform
  design of 2026-11-10 was never committed here; it goes into olympus directly.
- `tests/hestia-*.nix` (five files, two of them VM tests)
- `scripts/check-hestia-mail-dns.sh`, `scripts/stalwart-dkim-record.sh`

**Stays here, cleaned** (the code is generic; examples and asserts are not):

- `modules/server/hosting/*` (mail, Odoo, Traefik, backup) stays public by default (Q4).
  Its example domains become `example.org`.
- `modules/server/monitoring/options.nix`: the example IP becomes a documentation IP.
- `tests/monitoring.nix`, `tests/monitoring-targets-from.nix`, `tests/public-probes.nix`:
  they name hestia and assert its addresses. They get stand-in hosts.
- `docs/lodestar.md`, `docs/monitoring.md`, `AGENTS.md`: the hestia and themis lines say
  "see olympus".
- `modules/common/lodestar/agent.nix` has the repo URL fixed in the code. It becomes an
  option, so a host can say which repo it follows.

## 6. New problem: the aggregators

Four parts of this repo read **every host's configuration at build time**, through
`inputs.self.nixosConfigurations`:

- the router (the front-door routes of every host: `tools.routesFrom`),
- the monitor (scrape targets, public-site probes, log budgets, Grafana tenants),
- Kanidm (which hosts may use which app: `tools.accessFrom`),
- the Lodestar server (the host list: `lodestar.lib.hostsFrom`).

After the move they cannot see hestia and themis, because those hosts are in another
repo. A repo cannot import the repo that imports it. The result without a fix: the
monitor stops watching hestia's mail, Odoo and the client sites; Lodestar does not list
them.

Options for the monitor and the router:

- **D1 (recommended): a short static list in nixos-config.** Each external host has a
  name, a Tailscale IP, the exporter ports, and the public URLs to probe. It leaks the
  Tailscale IP and the public site names, nothing else. Two places to edit when a host
  changes.
- **D2: discovery by Lodestar.** Lodestar evaluates each repo's data at runtime and
  serves it (for example as a Prometheus HTTP service-discovery list). No static list,
  but more work, and it only comes after the Lodestar change.
- **D3: the monitor moves into olympus.** olympus can see both repos. But the monitor
  watches the homelab too, and a private repo would then hold the homelab's monitoring.

For the Lodestar server: see section 7.

## 7. Lodestar with several repos

What exists today (read in `~/workspace/repos/lodestar`, 2026-12-08):

- The server config has one `repo_url` and one `push_url`, one git mirror in the shared
  state, and one promote pair (`unstable` to `stable`).
- A channel is a branch name. The build gate builds every Linux host of a channel at the
  channel's head; the head comes from the one mirror.
- The host list is a static file made at build time by `lodestar.lib.hostsFrom` over this
  flake's configurations.
- The agent already has its own `repoUrl` and `channel` per host. So an agent can follow
  any repo today; the server cannot yet.

What has to change (the design is for a planner to settle, not for this list):

- Server config: a set of repos (URL, push URL, promote pair, deploy key) instead of one.
- The mirror, the poller's fetch, the channel heads and the build gate: keyed by
  repo and channel, not by channel only.
- A host belongs to one repo. Host names stay unique across repos (the existing check
  already refuses the same name twice).
- API, CLI and dashboard: show the repo; promote per repo.
- The host list: entries carry a repo. Source of the list: a static entry per external
  host (matches D1), or the server evaluates each repo's `lodestar` output at runtime
  (matches D2, and removes the build-time cycle for good).
- Private repos: the mirror and the builder fetch with the read-only token (they run on
  servers that have it). The agent on hestia and themis fetches as the host's user: the
  token file is `root:wheel` mode 0440, so check that the host user is in `wheel`.
- A server with one repo in its config must behave exactly as today. That is the gate
  for existing hosts.

Effort: a read-only planner session first. Then roughly 3 to 5 days of worker time in
the lodestar repo (a guess until the planner has read the 22 uses of the mirror
and the 38 files that mention a channel). Lodestar is deployed through its own PRs and a rebuild of nixos-manager
(`lodestar-deployment-review`).

## 8. What was checked

Verified (two throwaway spikes, 2026-12-08):

- nixos-config exports `mkSystem` and `discoverHosts` (4 added lines). A separate flake
  with the two host files and an input on that nixos-config builds `hestia` and
  `themis`. They evaluated to the same result as in the untouched tree: a hash of host
  name, `fileSystems`, open ports, systemd services and units, Tailscale flags,
  `hosting.*` option names, Lodestar agent enable and repo URL, and the list of opnix
  secrets was equal for both hosts.
- The read of the code in sections 6 and 7 (`grep` of `inputs.self.nixosConfigurations`;
  the Lodestar server config and state).

Not verified:

- A build of the olympus toplevels (only evaluation).
- A real `git+ssh` fetch of a private GitHub repo through the token helper (the spikes
  used local `git+file` inputs).
- The Macs and the workstations: not touched by v2, but their evaluation must still
  work after the exports are added.
- That the `github-readonly` token can be widened to olympus (it may belong to the
  personal account, not the org).
- That the host user on hestia and themis can read the token file.

## 9. Phases

**Phase 0: not part of the split.**

- PR #29 (themis) is merged and promoted, and themis is reinstalled from nixos-config.
  The split does not block it. themis moves to olympus later (phase 6).
- Exit test: themis is online in `lodestar status`.

**Phase 1: the Lodestar plan.**

- A read-only planner reads the lodestar repo and writes the design of section 7:
  config shape, data model, migration, API, tests, the order of the PRs.
- Owner answers Q4 to Q7 first.
- Exit test: a plan the owner has read, with the old single-repo behaviour pinned as a
  test.

**Phase 2: Lodestar builds it.**

- Estimate: 3 to 5 days of worker time, in small PRs in the lodestar repo. The owner
  reviews each. Rust: tests first, clippy clean.
- Exit tests: the existing test suite and the VM test pass unchanged; a new test runs
  two repos side by side; `nix flake update lodestar` here changes nothing for the
  current hosts; nixos-manager is rebuilt and shows every host as before.

**Phase 3: the public PR in nixos-config.**

- Estimate: 2 to 3 hours.
- The two exports, the agent repo option, the static external-host list (D1) or nothing
  (D2), the clean-up of section 5. The moves wait for phase 6.
- Exit tests: every host evaluates and builds the same as before; the public tree has no
  address, domain or account of hestia; nixfmt is clean.

**Phase 4: the olympus repo.**

- Owner creates `vanWaaijProductions/olympus` (private) and widens the token.
- Estimate: 2 to 3 hours of agent work. A first commit with a README, then a PR with the
  host files, docs, tests, scripts and the small `flake.nix`.
- Exit tests: `nix flake check` and the hestia and themis toplevels build from olympus;
  the hestia and themis hash equals the one from nixos-config (section 8); no credential
  in the diff.

**Phase 5: register olympus in Lodestar.**

- Add the repo and the two host entries to nixos-manager's config. Do not move any host
  yet.
- Exit test: the dashboard shows the repo and the channel heads of olympus.

**Phase 6: move the hosts, one at a time.**

- First themis (nothing serves yet), then hestia (mail; do it in a quiet hour).
- For each host: set its repo option to olympus, delete the host file from nixos-config
  in the same step, re-clone `~/.flake` from olympus on the host, apply.
- Exit tests per host: online in `lodestar status`, the apply is clean, the toplevel
  differs from before only in the revision, and its services still answer (mail
  ports, Odoo login).

**Phase 7: after.**

- Write the two-repo workflow in `AGENTS.md`. Move this plan into olympus.

## 10. Rollback

Each phase can be undone alone: close the PR, or revert it and promote again.
In phase 6 a host moves back by restoring its file in nixos-config and its old repo
option; Lodestar keeps listing it under the other repo until the entry is removed.

## 11. Risks

| Risk | What it does | Answer |
|---|---|---|
| Lodestar change breaks the existing hosts | Applies stop for the whole fleet | Single-repo behaviour pinned by tests; deploy to nixos-manager only after the owner's review |
| Aggregators lose hestia and themis | No monitoring of mail, Odoo, client sites | Decide D1 or D2 before phase 6; do not move a host before its monitoring entry exists |
| The agent on a moved host cannot fetch olympus | The host stays on its old commit | Phase 5 checks the token and the `wheel` membership; phase 6 moves one host at a time |
| The agent host cannot read the token (`root:wheel`) | My local evaluations fail | Use the `gh` credential helper; test it in phase 4 |
| Two lock bumps for shared changes | A change in the shared modules reaches hestia only after `nix flake update nixos-config` in olympus | Written in `AGENTS.md`; olympus follows `stable` of nixos-config |
| Renamed repo URL in the agent module | Hosts clone the wrong repo | The new option has no default that hides a mistake; assert it is set when `fleet = true` |
| The history stays public | Old hestia files remain readable | Accepted; a history rewrite would break every clone and lock |

## 12. Only the owner can do

| Task | When | Time (estimate) |
|---|---|---|
| Answer Q1 to Q7 below | now | 10 min |
| Read the Lodestar plan and answer its open points | phase 1 | 30 min |
| Review each Lodestar PR (several) | phase 2 | 2 hours in total |
| Say "go" to merge, promote and rebuild nixos-manager | phases 2, 3 | 10 min |
| Create `vanWaaijProductions/olympus`; widen the `github-readonly` token to it (if the token is personal, make a new one with the org as owner and put it in 1Password) | phase 4 | 10 to 20 min |
| Review the olympus PR and this repo's PR | phases 3, 4 | 50 min |
| Re-clone `~/.flake` from olympus on hestia and themis | phase 6 | 15 min |
| Watch the first applies of each moved host | phase 6 | 20 min |

Total owner time: about 4.5 hours, over a few weeks. The calendar is set by phase 2.

## 13. Questions

**Q1. Do the two operating docs, `docs/mail.md` and `docs/odoo.md`, move to olympus?**
They describe the generic modules but carry the real domain names. Recommended: move.

**Q2. The homelab's Storage Box account.**
Hestia has its own sub-account; the homelab has another under the same main number, in
the public backup modules. Moving hestia's lines does not hide the main number.
Recommended: leave it (a user name alone cannot log in; the key is in 1Password).

**Q3. Do plans about hestia or themis live in olympus from now on?**
Recommended: yes. This plan moves in phase 7.

**Q4. Do the hosting modules (mail, Odoo, Traefik, backup, about 3100 lines with the mail plan tool) stay in nixos-config or move to olympus?**
Staying keeps olympus small and the change small. Moving makes the public repo hold no
hosting code at all, but it means untangling the monitor, which reads `hosting.mail`
and `hosting.traefik` of every host. Recommended: stay, with example values only.

**Q5. Monitor and router: D1 (a static list in nixos-config), D2 (Lodestar serves it) or D3 (the monitor moves)?**
Recommended: D1 now, D2 when Lodestar has several repos.

**Q6. Should a read-only planner write the Lodestar design before any code?**
Recommended: yes. The change touches the mirror, the build gate, the data and the API.

**Q7. Do hestia and themis follow channel names `unstable` and `stable` in olympus too?**
Recommended: yes, the same two names and the same promote pair. One habit for both.

Defaults I apply unless you object: the host names `hestia` and `themis` stay in public
comments; olympus has the branches `unstable` and `stable`; nothing moves before
phase 6.
