# Plan: move the hosting hosts into a private repo, olympus

Status: DRAFT. Nothing is built. Written 2026-12-08.

## 1. Summary

This repo is public. It shows the layout of the homelab and of the two Hetzner servers
that carry client and business services: hestia (mail, Odoo) and themis (client sites,
Orakel first). None of it is a secret. There is no credential in the git history (a
pattern scan found only variable names and test fixtures). But it is a map, and the
hosting side is the part that touches clients.

The decision (owner, 2026-12-08): option 3. Keep this repo public. Move the hosting hosts
and everything that names their addresses, domains and accounts into a new **private**
repo, `vanWaaijProductions/olympus`. This repo takes olympus as a flake input.

What this does not do: it does not remove anything from the git history. What was
published stays published. This only stops new detail from going out.

## 2. Decisions already made

| Decision | Answer |
|---|---|
| Which option | 3: split, not "all private" |
| Name and place | `vanWaaijProductions/olympus`, private |
| Generic hosting modules | Stay public (default; question Q1 asks again) |

## 3. How it works

olympus is a plain git repo with **no `flake.nix`**. It is a flake input with
`flake = false`. Nix fetches it and gives us its folder. `systems.nix` reads host files
from two places and merges them.

```
  nixos-config (public)          olympus (private)
  ---------------------          -----------------
  flake.nix  -- input ---------> hosts/servers/hestia.nix
  systems.nix  reads both        hosts/servers/themis.nix
  modules/  (generic code)       tests/  docs/  scripts/
  hosts/    (homelab, laptops)
```

- `flake.nix` gets: `olympus = { url = "git+ssh://git@github.com/vanWaaijProductions/olympus"; flake = false; };`
- `systems.nix` gets: the hosts of `./hosts` merged with the hosts of
  `inputs.olympus + "/hosts"`. The merge refuses the same host name in both places.
- `programs.nix` imports the hestia checks from `inputs.olympus + "/tests/..."`.
- Servers already rewrite `ssh://git@github.com/` to https and answer git with the
  read-only token (`modules/server/secrets/github.nix`). So no new module is needed.
- `flake.lock` holds only the URL, the commit and a hash of olympus. No secret.

## 4. What moves, what stays, what is cleaned

**Moves to olympus** (a fresh history; the files are removed here in the same PR):

- `hosts/servers/hestia.nix`, `hosts/servers/themis.nix`
- `docs/hestia-*.md`, `docs/orakel-hestia-temporary.md` and its folder, `docs/themis.md`,
  `docs/mail.md`, `docs/odoo.md`
- `docs/plans/2026-11-30-odoo-mail-peppol-design.md` and this plan. The hosting platform
  design of 2026-11-10 was never committed here; it goes into olympus directly.
- `tests/hestia-*.nix` (five files, two of them VM tests)
- `scripts/check-hestia-mail-dns.sh`, `scripts/stalwart-dkim-record.sh`

**Stays here, cleaned** (the code is generic; the examples and asserts are not):

- `modules/server/monitoring/options.nix`: the example IP becomes a documentation
  address.
- `modules/server/hosting/mail.nix`, `odoo.nix`, `traefik.nix`: example domains become
  `example.org`.
- `tests/monitoring.nix`, `tests/monitoring-targets-from.nix`, `tests/public-probes.nix`:
  they name hestia and assert its Tailscale addresses. They get stand-in hosts, and the
  hestia-specific asserts move to olympus.
- `docs/lodestar.md`, `docs/monitoring.md`, `AGENTS.md`: the hestia and themis lines say
  "see olympus" and carry no address, domain or account.

**Stays as it is:** the host names `hestia` and `themis` in comments and file names.
They are not sensitive and removing them would make the code harder to read.

## 5. What was checked

Verified (a throwaway spike, 2026-12-08):

- The two host files moved into a local git repo, used as a `flake = false` input with
  the `systems.nix` change above. `nix flake lock` accepted it.
- Both hosts then evaluated to the **same** result as before: a hash of host name,
  `fileSystems`, open ports, the list of systemd services and units, the Tailscale
  flags and the `hosting.*` option names was equal for hestia and for themis.
- The flake still lists twelve NixOS hosts, hestia and themis among them. (The list was
  read after the split only; the two Macs were not part of the spike.)

Not verified:

- A build of the toplevels from the split tree (only evaluation).
- A real `git+ssh` fetch of a private GitHub repo through the token helper. The spike
  used a local `git+file` input.
- That the token's owner can be widened to olympus (see Q-owner in section 9).
- That the other hosts' own evaluation works (workstations, the Macs, the Lodestar
  builders). Each one has to be able to read olympus, see risks.

## 6. Phases

**Phase 0: before the split (not part of it).**

- PR #29 (themis) is merged and promoted, and themis is reinstalled.
- Exit test: themis is online in `lodestar status` and holds the opnix token.

**Phase 1: the repo and the token.**

- Owner creates `vanWaaijProductions/olympus` (private) and adds it to the repositories
  of the `github-readonly` token. The token's value does not change, so nothing has to
  be applied to the servers.
- Exit test: from one server, `git ls-remote https://github.com/vanWaaijProductions/olympus`
  with the credential helper prints a commit.

**Phase 2: fill olympus.**

- Estimate: 1 to 2 hours of agent work.
- A first commit on `main` with a README, then a branch and a PR for the owner to
  review: the files of section 4, with the owner's identity and no tool trailers.
- Exit test: the owner has read the PR. No credential in the diff.

**Phase 3: the public PR in this repo.**

- Estimate: 2 to 3 hours of agent work.
- The input, the `systems.nix` merge with the duplicate check, the `programs.nix` imports,
  the removals, the clean-up of section 4. One PR, a draft until phase 5.
- Exit tests:
  1. `nix eval` of every host's toplevel and every flake check from the PR tree,
     against the same tree with olympus supplying the files (the probe of section 5, for
     all twelve hosts).
  2. `nix build` of the hestia and themis toplevels.
  3. A search of the public tree for the public IP of hestia, the Storage Box
     sub-account ids of hestia, and the client domains finds nothing. The homelab's
     own Storage Box lines are the known exception (Q2).
  4. nixfmt is clean.

**Phase 4: dry run on the agent host and the builders.**

- The agent host and the builders (nixos-manager, cache) evaluate the PR tree with
  the real olympus. They use the token.
- Exit test: `nix eval` of all hosts works on each of them.

**Phase 5: rollout.**

1. Check that the token file exists on **every** server, including themis. (It does not
   exist on a host that never got the opnix token.)
2. Merge the olympus PR, then this PR, then promote `unstable` to `stable` (list what
   ships first: `git log origin/stable..origin/unstable`).
3. Apply in this order: nixos-manager (it computes the host list), cache, the other
   servers one at a time, hestia, themis, iris last.
4. Exit test: `lodestar status` shows every host online with no failed apply, and the
   toplevels of hestia and themis did not change except the revision.

**Phase 6: after.**

- The workflow for a hestia or themis change is now two steps: a commit in olympus, then
  a PR here that moves the lock (`nix flake update olympus`). Write it in `AGENTS.md`.
- Move this plan into olympus.

## 7. Rollback

Before the promote: close the PRs. After the promote: revert the public PR and promote
again. The host files come back into this repo. No server needs olympus for that.

## 8. Risks

| Risk | What it does | Answer |
|---|---|---|
| A host cannot read olympus | Its whole flake fails to evaluate | Phase 5 step 1; olympus is promoted only after the token is checked on every server |
| themis has no token yet | It cannot evaluate after the promote | Place the opnix token at install (`docs/themis.md`); check in phase 5 |
| The agent host's own user cannot read the token (it is `root:wheel`) | The agent cannot evaluate the flake locally | Use the `gh` credential helper for the agent's own evaluations; test it in phase 4 |
| Workstations and Macs need access | Their evaluation fails | They use SSH keys; check that the key reaches the org repo, also on the work Mac |
| The public flake no longer evaluates for others | A stranger cannot build it | This is the price of option 3; accepted |
| Two-step changes | A hosting change takes a commit and a lock bump | Written in `AGENTS.md`; one extra PR |
| The installer cannot fetch olympus | `nixos-install --flake` fails | Install from a prebuilt closure with `nixos-install --system` |
| The history stays public | Old hestia files can still be read | Accepted; a history rewrite would break every clone and lock |

## 9. Only the owner can do

| Task | When | Time (estimate) |
|---|---|---|
| Answer Q1 to Q3 below | now | 5 min |
| Create `vanWaaijProductions/olympus`, private (or tell me to) | phase 1 | 2 min |
| Add olympus to the `github-readonly` token. If the token belongs to your personal account and not to the org, it needs the org as owner: you may have to make a new one and put it in 1Password | phase 1 | 5 to 15 min |
| Run the `git ls-remote` check on a server | phase 1 | 3 min |
| Review the olympus PR | phase 2 | 20 min |
| Review this repo's PR | phase 3 | 30 min |
| Say "go" for merge, promote and applies (the gate is yours) | phase 5 | 5 min, plus waiting |

Total owner time: about 1.5 hours, spread over several days.

## 10. Questions

**Q1. Do the two operating docs, `docs/mail.md` and `docs/odoo.md`, move to olympus?**
They describe the generic modules but carry the real domain names. Moving them costs
nothing and removes the names. Recommended: move. The code comments in the modules stay.

**Q2. The homelab's Storage Box account.**
Hestia has its own sub-account. The homelab has another one under the same main account
number, written in the public backup modules. Moving hestia's lines does not hide the
main number. Options: leave it (recommended: a user name alone cannot log in, the SSH key
is in 1Password), or turn the user and host of every box into 1Password references.
The second is more work and changes the backup modules.

**Q3. Should the plan documents live in olympus from now on?**
Plans that name addresses and accounts would not go out. Recommended: yes, for every
plan about hestia or themis. This plan moves in phase 6.

Defaults I apply unless you object: the generic hosting modules stay public; olympus has
one branch (`main`), because the lock pins a commit; the host names stay in comments.
