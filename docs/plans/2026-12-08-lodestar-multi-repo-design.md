Status: COMPLETE

# Lodestar with several git repos: design and build plan
Read-only plan, 2026-12-08, on Lodestar `origin/main` at `98172b61d26d` (`src/.commit`).
Lodestar paths are relative to `src/`; consumer paths are in `nixos-config-orakel`. Tags:
`[verified]` I read the code or ran a read-only command; `[reported]` a document says it;
`[inferred]` my conclusion, not checked. All efforts (h = hours) are estimates.

Terms: **repo**: a git repository with a flake that Lodestar manages, named in the server
config. **channel**: a branch hosts follow (`unstable`, `stable`); **head**: its newest
commit. **mirror**: the server's bare copy of a repo
(`/var/lib/lodestar-server/mirror.git`). **channel key**: the pair (repo, channel).
**build gate**: every Linux host of a channel is built at a commit on the builder before
any agent may apply it; a **prebuild** does this for a new head in the background; the
**index** `builds/channels.json` names the built head per channel, and the cache keeps
what it names. **desired apply**: the apply a host should run; the poller **re-sends** it
if missed. **host source**: a build-time file (today) or a runtime `nix eval` (new).
**contested host**: a host that two repos list.

## 0. Where I read the brief differently, and decisions I took
TL;DR: four readings differ from the brief or the owner's plan; nine decisions fill gaps.
The largest: no database column is needed, and `olympus-lib` is not a Lodestar repo.

**Where I read the brief differently**

1. **"Behave exactly as today"** with one repo: every existing route, JSON field, CLI
   line, metric series, audit detail and file keeps its name, shape and value. New JSON
   fields, metric families and files under new paths are allowed: no reader rejects them
   [verified: no `deny_unknown_fields`; no default case in the web's message switch,
   `web/src/connection/ConnectionProvider.tsx:316-352`]. Byte-identical JSON: +2 h (Q2).
2. **The SeaORM migration**: no table needs a repo column (section 2). Every table is
   keyed by host or apply id, and a host is in one repo. A migration would also block
   rollback: `Migrator::up` (`lodestar-server/src/db/connection.rs:16`) fails when the
   database has a migration the binary does not know (sea-orm-migration 1.1.20
   `src/migrator.rs:121-130`) [verified in the crate source].
3. **Three repos or two**: the owner's plan says Lodestar "manages all three repos" (§1,
   §3); the brief says the hosts of the two host repos. `olympus-lib` has no hosts, so it
   is not registered. Only the updater could use it (Q3).
4. **"Point `origin` of `~/.flake` at the new repo"** (plan §9, phase 5) is not enough.
   The agent ignores `origin`: it fetches `repoUrl` itself
   (`lodestar-agent/src/git.rs:133-140`). But it refuses a checkout that does not
   fast-forward (`lodestar-agent/src/checks.rs:24`) [verified], and the new repos have
   filtered, rewritten history [inferred]. So each host needs a fresh clone by hand
   (section 9).

**Decisions I took where the brief was silent**

- **D1** Repo names match `[a-z][a-z0-9-]{0,31}`. The single-repo name is `default`.
- **D2** A host is on channel C when the head of C lists it with channel C; the newer head
  breaks a tie; the previous list keeps a host that no head claims (4.3).
- **D3** A contested host belongs to the repo whose mirror holds its running commit (4.6).
  This rule also moves hosts during the rollout; no agent change.
- **D4** Index key: the bare channel for repo `default`, `<repo>:<channel>` otherwise. `:`
  is not legal in a channel name. The cache scripts accept any key
  (`nix/packages/cache-scripts.nix:41-49`) [verified]: no change on the cache host.
- **D5** One mirror per repo: `default` keeps `mirror.git`, others `mirrors/<name>.git`.
- **D6** Private fetch: one token file per repo; the server answers git's credential
  request itself and does not use the system helper (3.2).
- **D7** The updater stays on one repo (`updates.repo`); per repo is optional PR 12.
- **D8** The agent and its wire protocol do not change (6.5); one optional additive status
  field is PR 13.
- **D9** Service links (`links.json`) stay build-time, from the flake that builds
  nixos-manager. Links declared on workstation hosts leave the Services tab unless the
  server declares them; a runtime links output can reuse section 4 later.

## 1. Current state, with evidence
TL;DR: the single-repo assumption sits in one fixed host list (17 reads), one mirror (24
call sites) and every map keyed by a bare channel. Hosts and applies are keyed by host.

Counts [verified, `rg`]: `state.hosts` 17 reads, `state.mirror` 24 sites (25 matches),
each in 11 server files, plus `Mirror::open_or_init`
(`lodestar-server/src/server.rs:116`); "channel" in 39 server Rust files, 60 Rust files,
124 `.rs/.ts/.tsx/.nix` files; web 52 sites, CLI 11 (from a sub-search; 8 spot-checked).

### 1.1 Server (`lodestar-server/src/`)
| Place | Evidence | Single today |
|---|---|---|
| Config | `config/server_config.rs:14,18-21,33` | `hosts_file`, `repo_url`, `push_url`, `deploy_key_file`, `promote` |
| Host list | `config/managed_host.rs:8-16`, `main.rs:7` | no repo field; read once |
| AppState | `state/app_state.rs:23,26,55-62,71` | one `mirror`; fixed `hosts`; maps by channel; one action lock |
| Mirror | `mirror/git_mirror.rs:11-20,26-27` | `state_dir/mirror.git`; one URL pair, key, promote pair |
| Fetch | `git_mirror.rs:50-71` (refspec `:64`), `poller/poll_loop.rs:24-28` | one loop; errors only logged |
| Git env | `mirror/git_command.rs:79-80,83-91` | system/global config off; key in `GIT_SSH_COMMAND` |
| Heads, behind | `git_mirror.rs:75-100,137`, `state/snapshot.rs:12-33`, `state/host_view.rs:38-40` | bare branch name, one mirror |
| Promote | `git_mirror.rs:151-218`, `api/promote.rs:36-71` | one pair; audit `{commit, previous, channel}` (`:62`) |
| Updates | `git_mirror.rs:288-405` (`:300-306`), `updates/updater.rs:150-158,247`, `config/updates_config.rs:13` | one channel, one repo |
| Gate | `builds/channel_gate.rs:10-21,32-60`, `builds/channel_build.rs:13-58` | channel's hosts = all hosts with that name |
| Prebuild, backoff, building | `builds/prebuild.rs:15-22,66-97`, `build_backoff.rs:21`, `building_guard.rs:16-22` | keyed by channel |
| Index | `builds/gate.rs:26,30,244-293`, `builds/builder.rs:497` | `{channel: {current, previous}}` to `cache-publish` stdin |
| Results | `builds/gate.rs:525-526`, `builds/result_file.rs:10-26` | `<commit>.json`, hosts by name: can stay |
| Gate eval | `builds/builder.rs:339-357,413-416` | worktree of the one mirror |
| Apply | `api/apply_request.rs:25-41,138-188`, `api/channels.rs:22-33` | head of the one mirror; bare channel |
| Re-send | `poller/host_poll.rs:27-38,95-131,166-190` | gate by `host.channel` |
| DB | `migration/src/m20261012_000001_create_tables.rs:77-126`, `db/desired.rs:8-40` | `applies`, `desired_applies` keyed by apply id / host; no repo |
| Metrics | `updates/metrics.rs:170-199` | `lodestar_build_*{channel}` |
| Demo | `demo/start.rs:111-122`, `demo/repo.rs:79-122` | one throwaway repo |

### 1.2 Wire types, CLI, web, Nix, agent, consumer
| Place | Evidence | Single today |
|---|---|---|
| Proto (`lodestar-proto/src/dashboard/`) | `snapshot.rs:10-15`, `channel_view.rs:10`, `host_view.rs:23`, `builds_view.rs:24-28`, `ws_message.rs:13` | one promote pair; channel by name |
| Routes | `lodestar-server/src/api/app.rs:114-134` | `/channels/{c}/apply`, `/promote {commit}`, `/builds/...` |
| CLI | `lodestar-cli/src/cli.rs:19-55`, `commands/promote.rs:11-18`, `commands/rebuild.rs:28-55`, `commands/build.rs:33-70` | one pair; channel matched by name |
| Web (`web/src/`) | `pages/DashboardPage.tsx:51-70`, `components/fleet/PromoteCard.tsx:22-72`, `connection/client.ts:72-77` | cards by channel name; one promote card |
| Module | `nix/modules/server.nix:91-136,253-272,480-520` | `hosts`, `repoUrl` (required), `pushUrl`, `deployKeyFile`, `promote` |
| hostsFrom | `nix/lib/hostsFrom.nix:12-32` | `{channel, user, os, system}` per enabled agent, one flake |
| VM test | `nix/tests/vm.nix:7,106-113` | one remote; `pushUrl = repoUrl`; no promote |
| Agent | `lodestar-agent/src/config/agent_config.rs:21,27`, `git.rs:82-140`, `checks.rs:9-25`, `apply/wrapper.rs:86-100` | per host already: `repo_url`, `channel`; apply is `{apply_id, commit}` |
| Consumer | `modules/common/lodestar/agent.nix:15-24`, `modules/server/lodestar/server.nix:84-95` | `repoUrl` hard-coded (`agent.nix:23`); hosts, links from own flake |

Web sites: channel-keyed 14, commit-keyed 8, promote 8, snapshot/WebSocket 9, URLs 8,
updates 5. CLI: `rebuild --channel`, `promote`, `build status` need a repo; others do not.

### 1.3 The owner's plan section 7, checked against the code
| Claim in plan §7 | Verdict |
|---|---|
| One `repo_url`, `push_url`, mirror, promote pair | Correct (`server_config.rs:18-33`). Missing: one deploy key, one fixed host list, one action lock, index by bare channel. |
| A channel is a branch name | Correct (`git_mirror.rs:81-100`). |
| Gate builds every Linux host of a channel at its head, one mirror | Correct (`channel_gate.rs:10-21`). Re-sends and the updater use it too. |
| Host list: build-time file, `hostsFrom` over one flake | Correct (`server.nix:480-490`; consumer `server.nix:84-86`). |
| The agent has its own `repoUrl` and `channel` | Correct (`agent_config.rs:21,27`); it fetches `repoUrl`, not `origin`. |
| "22 uses of the mirror" | Low: 25 matches at 24 sites in 11 files, plus the constructor. |
| "38 files that mention a channel" | 39 server Rust files; 60 Rust files in all crates. |
| Config: URL, push URL, promote pair, deploy key | Also needs a fetch token and a host source per repo. |
| Mirror and builders fetch with the token | **Wrong.** Mirror git runs with system config off (`git_command.rs:79-80`): the helper (`modules/server/secrets/github.nix:52-60`) is never asked. The token is `root:wheel 0440` (`github.nix:47-49`); `lodestar-server` is not in `wheel` (`nix/modules/server.nix:446-447`). The builder never fetches the repo (`builder.rs:339-357`). |
| Host user must be in `wheel` (to check) | It is (`modules/common/users/user.nix:25`); agent git runs as it, with its groups (`lodestar-agent/src/privileges.rs:54-90`) and system config on (`git.rs:57-66`). |
| 3 to 5 days of worker time | Too low: about 96 h for the core PRs (section 8). |

## 2. The data model
TL;DR: keys change from channel to (repo, channel), in memory and in the build index. The
SQLite schema does not change, so an existing database is used as it is.

| Thing | Today | New |
|---|---|---|
| head, behind, subject | channel, one mirror | channel key, the repo's mirror |
| `building`, `build_durations`, `PrebuildQueue` | channel | channel key |
| `BuildBackoff` | (channel, commit) | (channel key, commit) |
| action lock (`app_state.rs:71`) | one | one per repo |
| index `channels.json` | `stable` | `stable` for `default`, `servers:stable` otherwise |
| results `builds/<commit>.json` | commit | unchanged |
| host list | fixed `Vec<ManagedHost>` | `ManagedHost.repo`; list swapped at runtime |
| updater last run | input | input; (repo, input) in PR 12 |

`ChannelKey { repo, channel }` is a new type; it gives the index key and the log text.
**Results stay keyed by commit**: a hash fixes the tree, so a commit builds the same
systems in any repo; host names are unique, so entries cannot collide [inferred].

| Table | Key | Repo column? | Why |
|---|---|---|---|
| `host_state` | `name` | no | a host is in one repo; names unique (brief decision 1) |
| `desired_applies` | `host` | no | same |
| `applies` | `apply_id` | no | the repo goes into the `apply_requested` audit details |
| `audit_events` | `id` | no | `details` (JSON) gains `repo`; new kind `repo-changed` |
| `sessions` | `id` | no | not about repos |

- **Re-send guard**: a desired apply is re-sent only when its commit is in the mirror of
  the host's current repo (`has_commit`, `git_mirror.rs:114`, made `pub(crate)`). When the
  poller sees a host change repo, it deletes the host's desired apply and writes a
  `repo-changed` audit event `{from, to, running}`.
- **Upgrade**: nothing to migrate. PR 1 pins table and column names
  (`an_existing_database_opens_unchanged`). If the owner still wants `applies.repo`: an
  additive `ADD COLUMN repo TEXT NULL` keeps every row, but a rollback must first delete
  its row from `seaql_migrations` (section 0, item 2). Not recommended.
- **Single-repo default**: the old config gives one repo `default`: `mirror.git`, bare
  index keys, bare channels. Nothing on disk moves.

## 3. Config shape
TL;DR: a `repos` list replaces the four repo fields; the old fields still read as one repo
named `default`. The NixOS module gets `repos.<name>` and keeps its old options.

### 3.1 Server config (`/etc/lodestar-server/config.json`)
```json
{ "repos": [
    { "name": "servers",
      "url": "https://github.com/vanWaaijProductions/olympus-servers",
      "push_url": "git@github.com:vanWaaijProductions/olympus-servers.git",
      "deploy_key_file": "/run/opnix/lodestarDeployKeyServers",
      "fetch_token_file": "/run/opnix/lodestarGithubReadonly",
      "promote": { "from": "unstable", "to": "stable" },
      "hosts": { "kind": "flake", "attr": "lodestar.hosts" } },
    { "name": "workstations", "url": "https://github.com/Waayway/olympus-workstations",
      "push_url": "...", "deploy_key_file": "...", "hosts": { "kind": "flake" } } ],
  "hosts_eval": { "timeout_secs": 300 },
  "updates": { "repo": "servers", "channel": "unstable", "software": {} } }
```

| Field (per repo) | Default | Meaning |
|---|---|---|
| `name` | required | D1; used in paths, URLs, metric labels |
| `push_url` | null | promote and updater push; null: never pushed to |
| `deploy_key_file` | null | ssh key for `push_url` |
| `fetch_token_file` | null | read-only token for an `https://` URL |
| `promote` | `unstable` → `stable` | null: promote off in this repo |
| `hosts` | required | `{"kind":"file","path"}` or `{"kind":"flake","attr"}` (attr default `lodestar.hosts`) |

**Old shape**: when `repo_url` is present, the server reads `repos = [{name: "default",
url: repo_url, push_url, deploy_key_file, promote, hosts: {kind: "file", path:
hosts_file}}]`. Both `repo_url` and `repos` is an error. Code: a raw struct with both
shapes and `#[serde(try_from)]` into `ServerConfig { repos: Vec<RepoConfig>, … }`. The
module keeps writing `push_url = repoUrl` when `pushUrl` is null
(`nix/modules/server.nix:517`).

**Validation** (at start; the server refuses to start, like today's checks):

- At least one repo; names valid and unique; URLs unique. `promote`: `from` ≠ `to`, both
  `valid_channel` (`git_command.rs:29-36`), `push_url` set (today a module assertion).
- `fetch_token_file` only with an `https://` URL; `hosts.attr` is dotted `[A-Za-z0-9_-]+`.
- `updates.repo` names a repo with `push_url`; required with several repos and tracked
  software; `updates.channel` is not its promote target
  (`config/updates_config.rs:116-122`).
- A host in two lists is not an error (4.6).

### 3.2 Private fetch (D6)
The mirror keeps system and global git config off (`git_command.rs:79-80`); this also
stops the consumer's `insteadOf` (`github.nix:55-58`) from turning the ssh push URL into
https. A repo with `fetch_token_file` gets, on its git calls only:
```
-c credential.helper=
-c "credential.https://github.com.helper=<server binary> git-credential <file>"
```
The context is the scheme and host of `url`. `lodestar-server git-credential <file>`
answers only `get` with `username=x-access-token` and `password=<first line>`, and prints
nothing when the file is unreadable. The token is never in argv or logs. The same settings
go to each `nix` the server runs in that repo's worktrees (host eval, gate eval, updater)
through `GIT_CONFIG_COUNT`/`GIT_CONFIG_KEY_n`/`GIT_CONFIG_VALUE_n`, so private flake
inputs fetch too [inferred: Nix runs `git` for `git+https`; the PR 4 test checks it]. The
file must be readable by `lodestar-server`: a second opnix secret of the same 1Password
item, `owner = "lodestar-server"; mode = "0400";`, like the deploy key (consumer
`modules/server/lodestar/server.nix:58-63`). Do not add `lodestar-server` to `wheel`.

### 3.3 NixOS module (`nix/modules/server.nix`)
```nix
services.lodestar-server.repos.<name> = {
  url = "https://github.com/…";            # required
  pushUrl = null;  deployKeyFile = null;    # push for promote and the updater
  fetchTokenFile = null;                    # read-only token, private https repo
  promote = { from = "unstable"; to = "stable"; };   # null: off
  hosts = { };                              # static list, like today's `hosts`
  hostsFromFlake = false;                   # true: runtime list (section 4)
  hostsAttr = "lodestar.hosts";
};
services.lodestar-server.hostsEval.timeoutSecs = 300;
services.lodestar-server.updates.repo = null;   # needed with several repos and software
```
- `repos = { }` (default): the old options build repo `default`; `repoUrl` becomes `nullOr
  str` (default null); `config.json` and `hosts.json` are the same as today (pinned in PR
  1).
- `repos` set: assert `repoUrl == null` and `hosts == { }`; write one
  `/etc/lodestar-server/hosts-<name>.json` per static repo, added to `restartTriggers`.
- Per repo: `hostsFromFlake` xor a non-empty `hosts`; `promote == null || pushUrl !=
  null`.
- One deploy key per repo: GitHub does not accept one deploy key on two repos [inferred:
  from how GitHub deploy keys work; not checked here].

## 4. Runtime host discovery
TL;DR: each host repo exports `lodestar.hosts` (from `lodestar.lib.hostsFrom`). The server
evaluates it at each channel head, one at a time, with a timeout, cached by commit.

### 4.1 The output, in each host repo (for example through olympus-lib)
```nix
lodestar.hosts = lodestar.lib.hostsFrom {
  inherit (self) nixosConfigurations darwinConfigurations;
};
```
`hostsFrom` already takes the configurations that enable the agent, which is what `fleet =
true` does (consumer `agent.nix:15-24`, `lib/mkSystem.nix:34-37`) [verified]. No new Nix
library code. `nix flake check` warns about the unknown output `lodestar` [inferred].

### 4.2 The call
For repo R and head C: `mirror.worktree_at(C, state_dir/repos/R/eval/C)`
(`git_mirror.rs:254`, as the gate does), then in that directory, as `lodestar-server`,
through `process.rs` (timeout, kill on drop):
```
nix --extra-experimental-features 'nix-command flakes' eval --json \
  --no-write-lock-file --option accept-flake-config false \
  --option allow-import-from-derivation false '.#lodestar.hosts'
```
plus the credentials of 3.2 for a private repo: the gate's flags (`builds/builder.rs:346`)
plus no IFD and no flake `nixConfig`. Then the worktree goes. The output must be `{<host>:
{channel, user, os, system}}`, at most 1 MiB and 500 hosts; each entry is checked (name as
`valid_host_name`, `builder.rs:98`; `valid_channel`; `os` `linux` or `darwin`; `system`
`[a-z0-9_]+-[a-z]+`; `user` set). A bad entry is dropped and named in the repo's errors.

### 4.3 Which commits, and a host's channel (D2)
The server evaluates the head of each channel of the repo: the promote pair plus every
channel a listed host names (at most 8).

- Host H is on channel C when the list at head(C) has H with `channel = C`.
- Two heads claim H: the newer wins (promote `from` before `to`, then by name).
- No head claims H (it changed channel on `unstable`, not promoted yet): H keeps its
  channel from the previous list; with no previous list it is not managed yet.

Why: every host the gate builds for C exists at head(C), so list and commit never
disagree. Today they can: a host deleted on `unstable` stays in `hosts.json` and fails the
`unstable` gate [inferred from `channel_gate.rs:10-21`, `builder.rs:413-416`]. A promote
costs no eval: the new `stable` head was already read as the `unstable` head.

### 4.4 Sandbox and limits
- As `lodestar-server` (not root, not `wheel`), in its state directory. No IFD: the eval
  never builds. No flake `nixConfig`: a repo cannot add substituters or keys.
- Timeout `hosts_eval.timeout_secs` (300 s); the process group is killed.
- One eval at a time over all repos; per repo, waiting evals collapse to the newest head
  (like `PrebuildQueue`, `builds/prebuild.rs:15-22`).
- Not a boundary against a hostile repo: evaluation reads what the user can read. The
  repos are the owner's own; accepted.

### 4.5 Caching, errors, and the dashboard
- Success: `state_dir/repos/R/hosts/<commit>.json` (`{commit, read_at, hosts, dropped}`),
  written atomically; non-head files go after 30 days (like results, `builds/gate.rs:24`).
- At start, cached lists of the current heads are read; only new heads are evaluated.
- Failure (exit code, timeout, bad JSON): not cached; retried after 30 s doubling to 10
  min per (repo, commit), checked at each fetch (reuse `BuildBackoff`).
- A repo with an error keeps its last good list; with none ever, it has no hosts. Other
  repos are not touched.
- When the merged list changes, each WebSocket session sends its viewer a fresh `Snapshot`
  (sessions send one at connect, `websocket/session.rs:23`): no new message type.

| Repo state | Repo header in the dashboard |
|---|---|
| ok | tooltip: "hosts from `ab12cd3` (`unstable`), read 3 min ago" |
| evaluating | "reading the host list of `ab12cd3`…"; the old list stays in use |
| eval failed | amber: "host list of `ab12cd3` failed: <first error line>; using `9f8e7d6` (2 h old)" |
| no list yet | red: "no host list: <error>"; the repo has no hosts |
| fetch failed | amber: "fetch failed 5 min ago: <error>; heads may be old" |

The same data goes to `RepoView` (6.1), `lodestar status` and the metrics (section 5).

### 4.6 A host in no repo, or in two repos (D3)
- **No list**: not polled, not shown, as today without a `hosts.json` entry. A host that
  leaves a list leaves the dashboard; its rows stay; it comes back with its history.
- **Two lists**: the host belongs to the repo whose mirror has its running commit
  (`running` of the last status, also from `host_state.last_status` after a restart;
  `-dirty` stripped). If no mirror or both have it: the first repo in config order, a
  "contested" badge and one log line. The other repo shows "also lists <host>, managed by
  <repo>". The gate builds the host only in its own repo. This rule moves hosts in the
  rollout (9).

### 4.7 Darwin hosts
`hostsFrom` reads `darwinConfigurations` too (`nix/lib/hostsFrom.nix:27`); the server
evaluates them on Linux. That works today: nixos-manager's build evaluates them for its
`hosts` (consumer `server.nix:84-86`), and the updater evaluates darwin systems on the
server (`updates/nix_runner.rs:144-152`) [verified code; working state inferred]. They
stay out of the gate (`builds/result_file.rs:29`). New: the eval fetches the workstation
repo's inputs (nix-darwin, nix-homebrew, …) into the server's store at runtime. That is
not a lock dependency, so brief decision 3 holds. Measure it before PR 7 (step R2).

## 5. Mirror, poller, build gate, prebuilds, promote, updater, metrics
TL;DR: all that holds a repo URL moves into one `Repo` object; all that is keyed by
channel is keyed by (repo, channel). The gate, its results and the cache protocol stay.

New `lodestar-server/src/repos/`: `Repo { name, mirror, hosts_source, hosts, action_lock,
fetch_state }` and `Repos` (config order). `AppState.mirror` becomes `AppState.repos`;
`AppState.hosts` becomes `state.hosts()`, an `Arc<Vec<ManagedHost>>` swapped on change.

| Part | Change |
|---|---|
| Mirror | one per repo (D5); code unchanged; `has_commit` `pub(crate)` |
| Fetch loop | `poll_loop.rs:17-30`: all repos concurrently (120 s per git call, `git_command.rs:14`); per-repo fetch state; then host evals, prebuilds, `ChannelsUpdated` |
| Heads, behind | `channels()` (`snapshot.rs:12`): one view per repo and channel; behind in the host's repo mirror |
| Applies | host: its repo; channel: needs (repo, channel); per-repo action lock |
| Gate | `gated_hosts`, `build_channel`, `known_failures` take a `ChannelKey`; `ensure_built` uses the repo's mirror for `worktree_at` |
| Index | key per D4; on write, keys of repos or channels no longer configured are dropped |
| Prebuild | by channel key; the global run lock stays (`prebuild.rs:17`): one build at a time |
| Re-send | channel key, plus the guard of section 2 |
| Retry | by commit (route unchanged); prebuilds each channel key whose head it is |
| Promote | per repo: candidate, push, audit with `repo` |
| Updater | core: only `updates.repo` (its worktree, its hosts `updater.rs:165,203,293`, its `push_lock` and pair). PR 12: `repos[].updates`, repo after repo |
| Start | `clear_stale_work` prunes worktrees in every mirror (`server.rs:121`) |
| Demo | unchanged (pinned); `--repos 2` adds a second repo (PR 11) |

| Metric | One repo (as today) | Several repos |
|---|---|---|
| `lodestar_build_last_result` | `{channel, result}` | `{repo, channel, result}` |
| `lodestar_build_last_timestamp_seconds`, `_duration_seconds` | `{channel}` | `{repo, channel}` |
| `lodestar_update_*`, `lodestar_software_*` | unchanged | unchanged (PR 12: `{repo, input}`) |
| new: `lodestar_repo_fetch_ok`, `lodestar_repo_hosts_ok`, `lodestar_repo_hosts` | `{repo}` | `{repo}` |

## 6. API, WebSocket, CLI and web
TL;DR: wire types gain `repo` fields and a `repos` list; new routes name the repo. Old
routes work unless ambiguous, then refuse (409 or 400). The agent does not change.

### 6.1 `lodestar-proto` (then regenerate `web/src/bindings/`)
| Type | Change |
|---|---|
| `RepoView` (new) | `name`, `url` (user info removed), `promote`, `promote_candidate`, `hosts_source`, `hosts_commit`, `hosts_read_at`, `hosts_error`, `fetched_at`, `fetch_error`, `contested` |
| `Snapshot` | `+ repos` (`serde(default)`); `promote`, `promote_candidate` as today with one repo, `null` with several (old clients hide promote) |
| `ChannelView`, `HostView` | `+ repo: String` (`serde(default)`) |
| `BuildView` | `+ repo: Option<String>`; `building`, `head_of`, `cached_for` stay channel names of that repo |
| `WsMessage`, `PromoteChannels`, agent types | unchanged (`ChannelsUpdated` carries the new `ChannelView`) |

Bindings that change: `ChannelView.ts`, `HostView.ts`, `BuildView.ts`, `Snapshot.ts`, new
`RepoView.ts` (`InputView.ts` in PR 12).

### 6.2 Routes (`lodestar-server/src/api/app.rs:114-134`)
| Route | Change |
|---|---|
| `GET /api/snapshot`, `/api/builds`, `/api/builds/recent` | additive fields only |
| `POST /api/repos/{repo}/channels/{channel}/apply` | new |
| `POST /api/channels/{channel}/apply` | as today when one repo has hosts on it; else 409 `channel stable is in repos servers, workstations: use /api/repos/<repo>/channels/stable/apply` |
| `POST /api/repos/{repo}/promote` (`{commit}`) | new |
| `POST /api/promote` | `{commit, repo?}`; without `repo`: as today when one repo has promote, else 400 `repo required` |
| host apply, logs, audit, `/builds/{commit}/retry`, `/updates` | unchanged (PR 12 adds `?repo=` to updates) |

New act routes join `act_routes()` (`app.rs:128-134`): same CSRF and admin rules.

### 6.3 CLI (`lodestar-cli/`)
- `status` and `build status`: a REPO column only with several repos; `status` prints one
  warning line per repo with a fetch or host-list error.
- `rebuild --channel <c> [--repo <r>]`: without `--repo`, the only repo with hosts on `c`,
  else exit 2 "channel c is in repos a, b: add --repo"; `awaited_build`
  (`commands/rebuild.rs:46-50`) matches repo and name.
- `promote [--repo <r>] [--yes]`: from `snapshot.repos`; `--repo` needed when several
  repos have promote on.
- Unchanged: `rebuild <host>`, `log`, `audit`, `build retry`, `updates`.
- Old CLIs (each host's CLI comes from its repo's `lodestar` input): all work except an
  ambiguous `rebuild --channel` (prints the 409 text) and `promote` with several repos,
  which says "promote is disabled on this server": wrong words, nothing moves. Its
  `rebuild --wait` may name the other repo's build while it waits (`rebuild.rs:50`).

### 6.4 Web (`web/src/`)
- One repo: the page looks exactly as today (pinned by a vitest in PR 1).
- Several: one section per repo (config order), titled with the name and its state line
  (4.5), holding its channel cards, promote card and host table.
- Keys and filters by (repo, name): `DashboardPage.tsx:56-65`,
  `ConnectionProvider.tsx:58-59` (`headsKey`), `connection/hooks.ts:135-136`
  (`buildsKey`), `components/fleet/PromoteCard.tsx:63-66`,
  `components/fleet/ChannelCard.tsx:33`, `client.ts:72-77` (new URLs); `channelRole(name,
  repo.promote)` (`lib/format.ts:228-230`).
- Builds tab: a repo tag per commit (`pages/BuildsPage.tsx:61-117`); the failed count sums
  over repos (`components/layout/PageShell.tsx:32`). Audit lines show `repo:channel` when
  details have `repo` (`format.ts:215-218`).
- An open old page stays read-only safe: its ambiguous actions get 409 or 400. Optional
  (+1 h): `Snapshot.version`, and new pages reload when it changes.

### 6.5 The agent and its wire protocol
No change. The server already sends `{apply_id, commit}` to an agent that fetches its own
`repoUrl` and checks its own channel (`lodestar-agent/src/apply/wrapper.rs:86-100`,
`checks.rs:9-25`). `/status`, `/apply`, logs and activations stay. Consumer change only:
the agent module in olympus-lib must take `repoUrl` from the host repo (today hard-coded,
`agent.nix:23`). Optional PR 13 adds `repo_url` and `channel` to `/status`
(`serde(default)`), so the server can show a host whose agent follows another repo.

## 7. Options and trade-offs
TL;DR: three choices decide most of the work. I recommend one mirror per repo, a typed
(repo, channel) key, and host lists read at every channel head with D2 and D3.

### 7.1 Mirror layout
| | A: one mirror per repo | B: one object store, refs per repo |
|---|---|---|
| How | `mirrors/<name>.git`, today's code per instance | `mirror.git` with `refs/repos/<name>/heads/*` |
| Code | small: `Mirror` is self-contained (`git_mirror.rs:11-20`) | every ref string changes (`head`, `behind_count`, `promote`, `push_lock`) |
| Credentials | per instance | switched per fetch in one directory |
| Isolation | a broken mirror hits one repo | one `write_lock` serialises all fetches and pushes |
| Disk | objects twice where history is shared (filtered history: almost none) | shared |
| Pin | `default` keeps `mirror.git` | layout of `mirror.git` changes (`tests/mirror.rs:129` reads it) |

**Recommendation: A.**

### 7.2 Carry the repo as a field, or in the channel name
| | A: `ChannelKey` and `repo` fields | B: prefixed name `repo/channel` |
|---|---|---|
| Ambiguity | none | `/` is legal in channel names (`git_command.rs:29-36`) |
| Agent | untouched | its channel stays bare: two names for one thing |
| Wire | additive fields | `ChannelView.name` changes meaning; old `--channel stable` fails |
| Work | more edits, found by the compiler | fewer edits, silent string bugs |

**Recommendation: A** in code and on the wire. A flat `repo:channel` string only where an
outside reader fixes the shape: a nested index `{repo: {channel: …}}` fails
`cache-publish` (`cache-scripts.nix:43-49`) and would need a cache-host deploy.

### 7.3 Where the host list comes from
| | A: static entries | B: runtime, `stable` head only | C: runtime, every head, D2/D3 |
|---|---|---|---|
| Fits brief decision 3 | no | yes | yes |
| List and gate disagree | as today | as today | never |
| Host moves between repos | edit the config | needs a rule | running-commit rule |
| Evals | none | 1 per `stable` move | 1 per new commit; promote free |
| Code | small | medium | medium (B + 4 h) |

**Recommendation: C.** B is the fallback for less code; it keeps today's list meaning.

## 8. The build plan
TL;DR: 11 core PRs (about 96 h) and 2 optional ones. PR 1 is tests only; PRs 1 to 4 and 13
can be reviewed alone. The gate of every PR: the PR 1 pins pass without edits.

Each PR: failing tests first; `cargo test --workspace`, clippy `-D warnings`, `fmt`;
vitest, `tsc`, web build when `web/` changes; `nix flake check --no-build`.

| # | Scope and main files | Tests first | Extra gate | h | Needs |
|---|---|---|---|---|---|
| 1 | test: pin single-repo behaviour (server, CLI, web, Nix tests; `tests/support/server_config.rs`) | the pins below | green on today's code; no `src/` change | 8 | none |
| 2 | refactor(server): `Repo`, `Repos`, `ChannelKey`, `state.hosts()`, still one repo | `channel_key_display_and_index_key` | no JSON or file change | 12 | none |
| 3 | feat(server): `repos` config, old shape, checks (`config/repo_config.rs`) | `old_fields_read_as_one_default_repo`, `repos_with_repo_url_is_an_error` | none | 6 | none |
| 4 | feat(server): token fetch (`mirror/git_command.rs`, `git-credential`) | `git_credential_answers_get_only`, `token_fetch_through_http_backend` (basic auth) | argv unchanged without token | 6 | none |
| 5 | feat(server): several repos in the core (section 5 except the updater) | `tests/multi_repo.rs`: `same_channel_names_stay_apart`, `promote_moves_only_its_repo`, `index_keys_carry_the_repo`, `contested_host_follows_its_running_commit`, `resend_drops_a_commit_of_another_repo` | none | 14 | 2, 3 |
| 6 | feat(proto,api): `RepoView`, `repo` fields, routes, refusals | `old_channel_route_refuses_when_ambiguous`, `promote_without_repo_needs_one_repo` | bindings check | 8 | 5 |
| 7 | feat(server): runtime host lists (`repos/hosts_eval.rs`, `repos/host_rule.rs`) | fake Nix: `channel_rule_*` (cases of 4.3), `eval_failure_keeps_last_list`, `eval_is_cached_by_commit`, `eval_timeout_kills` | file lists untouched | 12 | 5 |
| 8 | feat(cli): `--repo`, REPO column | `rebuild_channel_needs_repo_when_ambiguous`, `promote_picks_the_only_repo` | none | 5 | 6 |
| 9 | feat(web): repo sections, promote per repo, build tags, state lines | vitest: two sections; promote acts on its repo | `tsc`, build | 10 | 6 |
| 10 | feat(nix): `repos.<name>`, old mapping; `nix/tests/vm-multirepo.nix` | two remotes, one `hostsFromFlake`, one https + basic auth + `fetchTokenFile` | old `vm` check green | 10 | 3, 4, 7 |
| 11 | feat: metrics `repo` label, demo `--repos 2`, docs | `build_metrics_get_repo_only_with_several_repos` | none | 5 | 5 |
| 12 opt | feat: updater per repo | `updater_pushes_only_to_its_repo` (other origin unchanged) | none | 7 | 5 |
| 13 opt | feat(agent): `repo_url`, `channel` in `/status` (`status.rs:51-69`) | `status_reports_repo_and_channel` | old server ignores it | 3 | none |

Core: 96 h (estimate; range 75 to 120 h), about 12 days at 8 h, not the plan's 3 to 5.

**New pins (PR 1):** `config.rs` `old_repo_fields_are_read_as_given` (`repo_url` "u",
`push_url` "p", `deploy_key_file`); `mirror.rs`
`fetch_uses_repo_url_and_push_uses_push_url` (two bare repos),
`mirror_is_created_at_state_dir_mirror_git`; `api.rs` `snapshot_key_sets_are_pinned`
(sorted keys of `Snapshot`, `HostView`, `ChannelView`, `ChannelBuildView`),
`promote_off_hides_the_pair_and_refuses`, `audit_details_are_pinned` (`apply_requested`,
`promote`, `apply-refused`, whole objects); `metrics.rs` `exposition_is_pinned` (full
text); `db.rs` `an_existing_database_opens_unchanged`; `lodestar-cli/tests/cli.rs`
`status_output_is_pinned`; `web/tests/single-repo.test.tsx` (card order, one promote card,
no repo heading); `nix/tests/server-config-golden.nix` (today's options give `config.json`
and `hosts.json` equal to a golden file; eval only).

**Existing pins, unchanged:** `lodestar-server/tests/build_gate.rs:403`
`recorded_commits_are_published_once`, `:706` `channel_index_tracks_current_and_previous`,
`:937` `an_updater_record_spanning_two_channels_advances_each_at_its_head`;
`tests/builder.rs:363` `publish_runs_the_command_over_ssh_with_the_channels_on_stdin`;
`tests/api.rs:440` `channel_apply_targets_only_that_channel`, `:491`
`promote_moves_stable_and_audits`; `tests/mirror.rs:181` `promote_fast_forwards_stable`,
`:447` `push_lock_rejects_the_promote_target`; `tests/metrics.rs:217`
`renders_the_build_families`; `tests/demo.rs:105` `demo_starts_and_serves_snapshot`;
`lodestar-cli/tests/cli.rs:104` `promote_reports_the_configured_pair`, `:454`
`build_status_prints_a_table`; `nix/tests/vm.nix` as a whole.

## 9. Rollout and rollback
TL;DR: first run the new code with the old config. Then add the new repos beside
nixos-config; a host moves only after the owner re-clones and rebuilds it by hand.

Before: the core PRs merged, both VM checks green. nixos-config gets the `lodestar.hosts`
output before the split, so the filtered repos (plan phase 4) inherit it. Each host's
agent `repoUrl` is its new repo (6.5). One write deploy key per repo; for the servers repo
a token secret readable by `lodestar-server` (3.2).

| Step | What | Who | Hosts see |
|---|---|---|---|
| R1 | Bump `lodestar` in nixos-config, promote, rebuild nixos-manager; old config | owner says go | nothing |
| R2 | On nixos-manager: `nix eval --json` of each new repo's `lodestar.hosts` as `lodestar-server` (time, memory); diff channels with nixos-config | owner, 20 min | nothing |
| R3 | Config to `repos`: `default` = nixos-config (listed first), `servers`, `workstations`, all `hostsFromFlake`; apply | owner | nothing: all hosts are contested and run nixos-config commits, so stay in `default` |
| R4 | Each workstation: clone the new repo on its channel, swap it in as `~/.flake` (keep the old one), rebuild by hand | owner by hand | runs a new-repo commit; within 60 s the server moves it, same channel; audit `repo-changed` |
| R5 | Servers one at a time, hestia and themis late, nixos-manager last (its new config lists the same repos) | owner | as R4; the server restarts once |
| R6 | No host runs nixos-config: remove `default`, apply; delete `mirror.git` by hand | owner | nothing |

- **Lodestar cannot do R4**: the agent never rewinds a checkout (`checks.rs:24`), and the
  new history is unrelated to the old one.
- **No host loses its channel**: the channel comes from the host file, which moves
  unchanged (plan §3); R2 checks it per host; D2 reads it from the new repo's heads.
- **Why `default` for nixos-config (Q1)**: `mirror.git` and the bare index keys stay, so
  nothing is re-cloned or republished. Another name costs a fresh mirror and a republish
  of each head (the recovery path of `docs/operations.md:357-368`).
- In R3 to R5 the builder prebuilds the heads of three repos (one at a time) and the cache
  keeps two commits for up to six channel keys: watch the cache disk.

| Rollback of | How | Data |
|---|---|---|
| PR 1 | revert | none |
| PRs 2 to 9, 11 to 13 | revert (after R3: first undo R3, the old code cannot read `repos`), release, rebuild nixos-manager | no DB change; older code ignores `mirrors/`, `repos/` and `x:y` index keys (the index is a string map, `builds/gate.rs:30`; old `cache-prune` keeps those commits longer) |
| PR 10 | revert; consumers use the old options | none |
| R1, R3 | nixos-manager back one generation | none; hosts unchanged |
| R4, R5 (one host) | swap the old checkout back, rebuild by hand: it runs a nixos-config commit and moves back | one `repo-changed` event |
| R6 | add `default` back | `mirror.git` re-cloned |

## 10. Risks and failure modes
TL;DR: each repo fails alone: its state line turns amber and its actions refuse, while the
other repos go on. A push to the wrong repo is impossible by construction, and tested.

| Failure | What happens | Answer |
|---|---|---|
| Private fetch fails (token missing, expired, unreadable) | that repo's heads get old; its applies refuse with 502 `mirror fetch failed` (`apply_request.rs:25-33`) | amber line, `lodestar_repo_fetch_ok 0`; PR 4 test; renew the token yearly (`github.nix:9-11`) |
| An agent cannot fetch the private repo | apply skipped `fetch-failed` (`apply/wrapper.rs:86-90`) | user in `wheel` (`user.nix:25`); check each server in R2 |
| One repo unreachable | as above; other repos fetch and act (concurrent fetch, per-repo locks) | `RepoView` state |
| A repo's output does not evaluate | last good list kept; amber line; backoff retry; none ever: no hosts | 4.5; PR 7 tests |
| Eval too slow or too large | killed after 300 s, a failure | measure in R2; raise the timeout |
| Two repos with the same host name | running-commit rule, else config order and a badge | 4.6; built once |
| Contested host in the wrong repo | the agent lacks that repo's commit: skipped `commit-not-found`; harmless | filtered history shares no recent commits [inferred] |
| Updater pushes to the wrong repo | cannot: push URL and key live in the repo's `Mirror`; the updater gets one `Repo` and checks its pair; deploy keys are per repo | PR 12 test `updater_pushes_only_to_its_repo` |
| Promote in the wrong repo | the route names the repo; the old route refuses when ambiguous | PR 6 tests |
| Old WebSocket client (open tab) | additive fields ignored; mixes same-named channels; its actions get 409 or 400, never a wrong action | reload; optional auto-reload |
| Old CLI on a host | 6.3; worst: a wrong "promote is disabled" message | bump `lodestar` in both repos soon after R1 |
| A bad commit drops a host from a list | it leaves the dashboard; nothing changes on the host | rows stay; the next good commit restores it |

## 11. Open questions
TL;DR: three questions, each with a default, so the work can start before the answers.
None blocks PR 1 to PR 7.

- **Q1** Keep the name `default` for nixos-config during the switch? **Default: yes** (no
  re-clone, no republish). Other: `nixos-config`, a clearer label for one republish.
- **Q2** With one repo, are additive JSON fields allowed (section 0, item 1), or must JSON
  be byte-identical? **Default: additive allowed.**
- **Q3** Should Lodestar manage `olympus-lib` for the updater? When the host repos take
  `nixpkgs` from the lib with `follows` (plan §3), a bump belongs in the lib. **Default:
  no in this series**: the updater runs on one host repo (`updates.repo = "servers"`,
  input as named there). A repo without hosts, checked by building its consumers, is a
  later design.
