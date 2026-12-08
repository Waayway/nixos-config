# Plan v3: three repos, olympus-lib, olympus-workstations, olympus-servers

Status: DRAFT v3. Nothing is built. Written 2026-12-08.

Changed since v2 (v1 and v2 are in the git history of this branch): the owner wants
**three repos**, not two: a lib with the defaults, one for workstations, one for servers.
"olympus" is the name of the whole style. Five questions (Q8 to Q12) were asked in chat
and **not answered yet**; this plan applies my recommended answer to each and says so.
Questions Q1, Q2, Q4 and Q5 of earlier versions are moot or smaller now (section 12).

## 1. Summary

Today one repo holds everything. Because of that, every host sits in one flake with
every input: a server carries nix-homebrew and the Companion modules in its lock, and
a workstation imports the Hermes Agent module (`lib/mkSystem.nix` imports
`inputs.hermes-agent` on every NixOS host, line 117). One repo also means one public map of the homelab and of the client hosts.

The new shape:

| Repo | Holds | Visibility (Q8) |
|---|---|---|
| `olympus-lib` | the builders, the shared helpers, the defaults every host gets | public |
| `olympus-workstations` | atlas, apollo, hermes, hephaestus and the desktop modules | public |
| `olympus-servers` | every server: homelab and hosting (hestia, themis) | private |

Each of the two host repos takes `olympus-lib` as a flake input and adds only the
inputs it needs. Lodestar manages all three repos.

What this does not do: it does not remove anything from the git history of
`nixos-config`. What was published stays published. It stops new detail from going out
and it cuts the input sprawl. Some detail is public by nature anyway: the public IP and
the client domains are in DNS and in certificate logs.

## 2. Decisions

Made by the owner:

- Three repos: lib, workstations, servers.
- "olympus" is the umbrella name of the style.
- Lodestar manages several repos (since v2).

Applied as my recommendation, because the questions timed out (section 12):
visibility (Q8), the fate of `nixos-config` (Q9), owner and names (Q10), order (Q11),
what "olympus" is (Q12).

## 3. How it works

```
        olympus-lib (public)
        builders, helpers, defaults
        inputs: nixpkgs, home-manager, ...
             ^                  ^
             | input            | input
  olympus-workstations     olympus-servers
  (public)                 (private)
  atlas apollo             router prod identity
  hermes hephaestus        nixos-manager monitor
  + nix-darwin,            iris cache hestia themis
    nix-homebrew,          + hermes-agent,
    companion-modules      deploy-rs, generators

  Lodestar (on nixos-manager, in olympus-servers)
    manages all three repos
```

- `olympus-lib` exports the NixOS builder `mkSystem`, the user and home builders, the
  host discovery, the helpers, and the **common modules** (boot, console, hardware,
  locale, networking, nix, packages, shell, system, users, the Lodestar agent).
- A host repo calls the builder with its own extra modules and extra inputs. The builder
  takes them as arguments; it no longer imports `hermes-agent` or `nix-darwin` itself.
- Each host repo keeps the rule "every module is always imported", inside its own tree.
  The host files keep the format they have today.
- Each host repo has its own `flake.lock`. `nixpkgs` and the shared inputs come from
  `olympus-lib` through `follows`, so there is one pin.

## 4. Which inputs go where

Read from the code on 2026-12-08 (`grep` of `inputs.<name>` in `lib/`, `modules/` and
`programs.nix`). The last column is my assumption for the cases the code does not settle.

| Input | Used by | Goes to |
|---|---|---|
| nixpkgs, nixpkgs-unstable | every host (`upkgs`) | lib |
| home-manager | the user builders, every host | lib |
| nixos-hardware | `modules/common/hardware` | lib |
| opnix | servers, and the Macs (the Lodestar agent key) | lib |
| lodestar | the agent on every host, the server on one | lib |
| nixvim | `modules/common/shell/neovim.nix` | lib |
| nix-darwin, nix-homebrew | `mkDarwin`, the Macs | workstations |
| nix-flatpak, companion-modules, rofi theme | `modules/workstation` | workstations |
| hermes-agent | `modules/server/agent` (imported on every host today) | servers |
| deploy-rs | `mkDeployNode` | servers |
| nixos-generators | `programs.nix` (the Proxmox image) | servers |

Size today: `modules/common` is small (about 575 lines), `modules/workstation` about
3200, `modules/server` about 9500. So `olympus-lib` stays thin.

## 5. What moves where

**olympus-lib:** `lib/` (the NixOS builder, `mkHome`, `mkUser`, `umport`,
`importCurDir`, `discoverHosts`), the generic part of `tools/`, `modules/common/`,
`modules/home.nix`, `docs/modules.md`, and the shared `AGENTS.md` rules.

**olympus-workstations:** `hosts/workstations/`, `modules/workstation/`, `wallpapers/`,
`mkDarwin`, the Mac-specific docs (`docs/gaming.md` and the like), its own `flake.nix`.

**olympus-servers:** `hosts/servers/`, `modules/server/`, `template/`, `mkDeployNode`,
the server `tools/` (the aggregators: routes, access, monitoring targets, public sites,
the mail plan), `tests/`, `scripts/`, `programs.nix` (packages and checks), and the docs
of the servers, hestia and themis.

**Left behind:** `nixos-config` (Q9). Its README points to the new repos.

## 6. What gets easier, what gets harder

| | One repo (today) | Three repos |
|---|---|---|
| Inputs on a server | All of them | Only what servers use |
| Public map | Homelab and hosting | Only the lib and workstations |
| Aggregators (router, monitor, Kanidm, host list) | Read every host | Read every server; no change |
| A change to a shared default | One commit | Commit in lib, then `nix flake update olympus-lib` in each consumer |
| Evaluation time of a host | The whole flake | Smaller flakes, faster |
| Lodestar | One repo | Three repos (large change) |

The earlier "aggregator problem" mostly goes away: the router, the monitor, Kanidm and
the Lodestar server all live with the servers, so they still see every server. What is
left is that the Lodestar server must also know the four workstations (section 7).

## 7. Lodestar with several repos

What exists today (read in `~/workspace/repos/lodestar`, 2026-12-08):

- One `repo_url`, one `push_url`, one git mirror in the shared state, one promote pair
  (`unstable` to `stable`).
- A channel is a branch name. The build gate builds every Linux host of a channel at the
  channel's head; the head comes from the one mirror.
- The host list is a file made at build time by `lodestar.lib.hostsFrom` over one
  flake's configurations.
- The agent already has its own `repoUrl` and `channel` per host.

What has to change (a planner settles the design):

- Server config: a set of repos (URL, push URL, promote pair, deploy key).
- The mirror, the fetch, the channel heads and the build gate: keyed by repo and channel.
- A host belongs to one repo; names stay unique across repos.
- API, CLI and dashboard show the repo; promote per repo.
- The host list: the servers come from `olympus-servers` as today. The workstations
  come from either a static entry per host (four names) or a runtime read of the
  workstation repo's output. The runtime read is cleaner and removes the build-time
  link between repos (Q5).
- Private repo (servers): the mirror and the builders fetch with the read-only token. On
  every server the agent fetches as the host user; the token file is `root:wheel` mode
  0440, so the host user must be in `wheel` (to check).
- A server with one repo in its config must behave exactly as today.

Effort: a read-only planner first, then roughly 3 to 5 days of worker time (a guess until
the planner has read the 22 uses of the mirror and the 38 files that mention a channel).
Lodestar is deployed through its own PRs and a rebuild of nixos-manager.

## 8. What was checked

Verified (throwaway spikes, 2026-12-08):

- `mkSystem` and `discoverHosts` can be exported by one flake and used by another flake
  that holds only host files. hestia and themis then evaluated to the same result as in
  the untouched tree (hash of host name, `fileSystems`, ports, systemd services and
  units, Tailscale flags, `hosting.*` option names, Lodestar agent settings, opnix
  secrets). This is the mechanism of the lib.
- The input usage table in section 4, and the four aggregators and their files.

Not verified:

- A split into three flakes with trimmed inputs. The spikes had two flakes and the same
  inputs. Whether `follows` keeps every consumer on one nixpkgs, and whether the
  builders can take extra modules as arguments without touching host evaluation, is the
  first job of phase 3.
- A build of any toplevel from the split trees (only evaluation).
- A real `git+ssh` fetch of a private GitHub repo through the token helper.
- That the `github-readonly` token can be widened to a new repo; that the host user on
  each server can read the token file.
- The Macs and the Linux workstations after the split (they are not touched by the
  spikes).

## 9. Phases

**Phase 0: not part of the split.**

- PR #29 (themis) is merged and promoted, and themis is reinstalled from nixos-config.
  The split does not block it. themis moves with the servers.
- Exit test: themis is online in `lodestar status`.

**Phase 1: the Lodestar plan.**

- A read-only planner writes the design of section 7: config shape, data model,
  migration, API, tests, the order of the PRs. The owner answers Q5 and Q6 first.
- Exit test: a plan the owner has read, with today's single-repo behaviour pinned as a
  test.

**Phase 2: Lodestar builds it.**

- Estimate: 3 to 5 days of worker time in the lodestar repo, small PRs, the owner reviews
  each. Rust: tests first, clippy clean.
- Exit tests: the existing tests and the VM test pass unchanged; a new test runs two
  repos side by side; nixos-manager is rebuilt and shows every host as before.

**Phase 3: cut out olympus-lib.**

- Estimate: 1 day of agent work, a guess.
- New repo from the history of `nixos-config` filtered to the lib paths. A new
  `flake.nix`. The builder takes extra modules and inputs as arguments. A spike first:
  a minimal workstation flake and a minimal server flake on the new lib, with the
  `follows` lines.
- Exit tests: both spike flakes evaluate hermes and router like the untouched tree
  (hash probe of section 8); `nix flake check` passes in the lib.

**Phase 4: cut out the two host repos.**

- Estimate: 1 to 2 days of agent work, a guess. History filtered per repo, so `git
  blame` still works. Each repo gets its `flake.nix`, its trimmed `flake.lock`, its
  `AGENTS.md`, its checks and tests.
- Exit tests, per repo: every host evaluates to the same hash as before (twelve NixOS
  hosts and the two Macs); all toplevels of the servers build on the builders;
  `nix flake check` passes; no input is imported that the repo does not use.
- The repos are created private first; the two public ones are made public only after
  the owner has read them (a secret scan before).

**Phase 5: register the repos in Lodestar and switch the hosts.**

- Add the three repos to nixos-manager's config.
- Switch repo by repo: workstations first (a rebuild by hand is the fallback), then the
  homelab servers one at a time, then hestia and themis last (mail; a quiet hour).
- For each host: set its repo URL, point `origin` of `~/.flake` at the new repo, apply.
- Exit tests per host: online in `lodestar status`, a clean apply, the toplevel differs
  from before only in the revision, and its services still answer.

**Phase 6: close the old repo.**

- README of `nixos-config` points to the three repos; archive it (Q9). Write the
  three-repo workflow into each `AGENTS.md`. Move the plans about servers into
  `olympus-servers`.

## 10. Rollback

Each phase can be undone alone. Before phase 5 nothing deployed changed: delete the new
repos. In phase 5 a host moves back by setting its repo URL back to `nixos-config` (it
stays alive until phase 6).

## 11. Risks

| Risk | What it does | Answer |
|---|---|---|
| Lodestar change breaks the existing hosts | Applies stop fleet-wide | Single-repo behaviour pinned by tests; deploy to nixos-manager only after review |
| A server cannot read the private servers repo | Its flake does not evaluate; applies fail | Check the token and the `wheel` membership on every server before phase 5; switch one host at a time |
| `follows` drifts | Two nixpkgs in one host | One check per repo that the lock holds one nixpkgs |
| Shared change needs three steps | A default changes in lib, then a bump in each consumer | Written in `AGENTS.md`; each consumer follows the lib's `stable` branch |
| Specialargs and `tools` split badly | A module cannot find a helper | Phase 3 spike; the hash probe over every host catches it |
| The agent host cannot read the token (`root:wheel`) | My own evaluations of the private repo fail | Use the `gh` credential helper; test it in phase 4 |
| Work Mac (atlas) cannot reach a repo | Its evaluation fails | Public repos need no key; check atlas in phase 4 |
| The history stays public | Old files remain readable in `nixos-config` | Accepted; a history rewrite would break every clone and lock |

## 12. Questions

Numbers are stable across versions. **Needs your answer** first; then the ones that are
decided or moot.

**Needs your answer (asked in chat, timed out; my recommended answer is applied):**

**Q8. Which repos are private?**
It decides whether the homelab map and hestia and themis stay readable.
Recommended: lib and workstations public, servers private (homelab and hosting). One
simple rule, and the lib and workstations stay shareable. Alternatives: all three public
plus a fourth private repo for hestia and themis only; all private; all public.

**Q9. What happens to `Waayway/nixos-config`?**
It holds all history today; PRs #28 and #29 point at it.
Recommended: three new repos with the history filtered per repo, and `nixos-config`
archived with a README that points to them. That keeps `git blame` and leaves no
dangling PRs. Alternatives: rename it to the lib; three fresh repos without history.

**Q10. Names and owner.**
Names: `olympus-lib`, `olympus-workstations`, `olympus-servers`.
Recommended: lib and workstations under `Waayway`, servers under `vanWaaijProductions`
(the read-only token for private repos already covers that organisation). Alternatives:
all three under the organisation; all three under `Waayway`.

**Q11. Order.**
Lodestar can manage one repo today.
Recommended: Lodestar several repos first, then split. It is the safest and the longest.
Alternatives: carve the workstations out first and let them leave Lodestar until it is
ready; split now and rebuild the servers by hand (not recommended).

**Q12. What is "olympus" itself?**
Recommended: only the naming style, repos named `olympus-<part>`. Alternatives: also a
small meta repo `olympus` (architecture, plans, the Lodestar repo list, owner tasks,
nothing deployed); or the name of the GitHub organisation.

**Still open from v2, narrower now:**

**Q5. How does the Lodestar server learn the four workstations?**
Recommended: a runtime read of the workstation repo's output (clean, comes with the
Lodestar change). Alternative: four static entries (quick, but a second place to edit).

**Q6. Should a read-only planner write the Lodestar design before any code?**
Recommended: yes.

**Q7. Same channel names in every repo?**
Recommended: `unstable` and `stable` with the same promote pair in all three. Workstations
keep following `unstable` and servers `stable`.

**Q3. Do plans about the servers live in `olympus-servers`?**
Recommended: yes. This plan moves in phase 6.

**Moot after v3:** Q1 (the mail and Odoo docs move with the servers), Q2 (the homelab
Storage Box account is in the private repo), Q4 (the hosting modules are in the private
repo anyway), the old options D1 to D3 (the aggregators stay together).

## 13. Only the owner can do

| Task | When | Time (estimate) |
|---|---|---|
| Answer Q8 to Q12 and Q5 to Q7 | now | 10 min |
| Read the Lodestar plan, answer its open points | phase 1 | 30 min |
| Review each Lodestar PR (several) | phase 2 | 2 hours in total |
| Create the three repos (or tell me to); widen the `github-readonly` token to the private one (a personal token needs the organisation as owner, so you may have to make a new one and put it in 1Password) | phase 3 | 20 min |
| Read the three new repos; say "go" to make the two public ones public | phase 4 | 1.5 hours |
| Say "go" to merge, promote, and rebuild nixos-manager | phases 2, 5 | 20 min |
| Re-point `~/.flake` on the servers and workstations that Lodestar cannot do itself; watch the first applies | phase 5 | 1 hour |

Total owner time: about 6 hours over several weeks. Phase 2 sets the calendar.
