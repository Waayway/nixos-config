# AGENTS.md

Guide for coding agents working in this repo: Thijs's Nix flake for every
machine he runs (NixOS laptops/desktop/servers and nix-darwin Macs), checked out
at `~/.flake` on each machine. Read this before changing anything.

## Machines

| Host | What | System | User | Folder |
|---|---|---|---|---|
| atlas | work MacBook Pro M4 Max, macOS 27 | aarch64-darwin | thijsvanwaaij | workstations |
| apollo | personal MacBook Pro M1 Pro | aarch64-darwin | thijsvw | workstations |
| hermes | Framework 13 (AMD) | x86_64-linux | waayway | workstations |
| hephaestus | desktop (AMD) | x86_64-linux | waayway | workstations |
| router | Proxmox VM 110, the front door (Traefik, split DNS, Tailscale Services) | x86_64-linux | router | servers |
| router-test | Proxmox VM 230, the router's test twin | x86_64-linux | router-test (unverified) | servers |
| prod | Proxmox VM 100, Nextcloud + Jellyfin + Immich (containers) | x86_64-linux | prod | servers |
| identity | Proxmox VM 111, Kanidm (`id.vanwaaij.com`), sign-in for apps and the router's gate (`docs/identity.md`) | x86_64-linux | identity | servers |
| nixos-manager | Proxmox VM 170, Lodestar server + Linux builder | x86_64-linux | manager | servers |
| monitor | Proxmox VM 140, Grafana + Prometheus + Loki, alerts (`docs/monitoring.md`) | x86_64-linux | monitor | servers |
| iris | Proxmox VM 101, Hermes Agent (Discord bot), dashboard `agent.vanwaaij.com` (`docs/agent.md`) | x86_64-linux | iris | servers |
| cache | Proxmox VM 171, build cache + Lodestar builder (docs/plans/2026-10-29-build-cache-design.md) | x86_64-linux | cache | servers |
| hestia | Hetzner Cloud CX23, the always-up node: mail (Stalwart), Odoo (`docs/mail.md`, `docs/odoo.md`) | x86_64-linux | hestia | servers |
| themis | Hetzner Cloud CX33, client production sites, Orakel first; the old `primary-server`, reinstalled (`docs/themis.md`) | x86_64-linux | themis | servers |

Homelab: Proxmox host `pve` (`ssh pve`, root, on the tailnet; LAN
10.0.10.0/24, gateway 10.0.10.1). Other VMs there still run Rocky/Debian and are
being migrated to NixOS (see `docs/plans/2026-10-12-fleet-manager-design.md`).
VM sizes (vCPU, RAM) and `onboot` are set on `pve` (`qm config <id>`), not in this
repo. **VM disks go on `store-lvm`** (1 TiB iSCSI LUN from TrueNAS;
`qm clone 9000 <id> --full --storage store-lvm`). `local-lvm` (338 GB NVMe thin
pool) is only for VMs that must run while TrueNAS is down: truenas (130), router
(110), vpn (118). store-lvm isn't backed up and stalls while TrueNAS restarts. Tailscale policy edits go through the API with the 1Password Homelab item
`tailscale-policy-authkey` (`docs/lodestar.md`). `docs/homelab.md` has the inventory.
Not managed by this repo: the old work laptop (`14m2max`), the Jenkins VM.

## Layout

- `flake.nix`: inputs only; outputs come from `systems.nix` (hosts →
  `nixosConfigurations`, `darwinConfigurations`, deploy-rs nodes) and
  `programs.nix` (packages: the proxmox template).
- `hosts/<category>/<name>.nix`: one file per machine. Categories are folders
  (`servers`, `workstations`); a host is `foo.nix` or `foo/default.nix`.
- `lib/`: building systems. `lib/default.nix` imports every file there into
  one attrset keyed by file name; `systems.nix` uses it as `builders`
  (`builders.mkSystem`, …). Files: `discoverHosts.nix`, `mkSystem.nix` (NixOS),
  `mkDarwin.nix`, `mkHome.nix` (home-manager), `mkDeployNode.nix` (deploy-rs),
  `mkUser.nix`, `umport.nix` (recursive importer), `importCurDir.nix`.
- `tools/`: helpers that modules, `programs.nix` and `tests/` call. Same
  `default.nix` pattern; every module gets it as the `tools` specialArg (use
  `tools.<name>`, not a relative import). Files: `mkAppCategory.nix`,
  `color.nix`, `routeType.nix`, `routesFrom.nix`, `accessType.nix`,
  `accessFrom.nix`, `accessProblems.nix`, `monitoringTargetsFrom.nix`.
- `modules/`: all configuration, in three roots that say who gets it. `*_home.nix`
  files are home-manager modules; everything else is a system module.
  - `common/`: every host. `boot console hardware locale lodestar networking nix
    packages shell system users` (hardware = nixos-hardware profiles + firmware).
  - `workstation/`: laptops, desktop, Macs. `apps darwin desktop development
    gaming hardware shell`.
  - `server/`: the Proxmox VMs. `agent backup homelab identity lodestar monitoring
    networking proxmox secrets services truenas users`.
- `modules/server/secrets/opnix.nix`: server secrets from the 1Password vault Homelab
  (opnix); no secrets live in the repo.
- `template/proxmox.nix`: base image for new Proxmox VMs.
- `docs/`: `lodestar.md`, `plans/` (designs and implementation plans, one pair per
  feature: `<date>-<topic>-design.md` and `<date>-<topic>-plan.md`), `modules.md` (module style).

## Rules (the user's conventions; follow them)

- **Every module is always imported.** `modules/system.nix` imports every file
  under `modules/` on every host. Never exclude a module per host or platform in
  the import list. A module switches its own config off by condition.
- **The folder must match the condition.** A file under `server/` is gated on
  `isServer` or a server-only enable option; under `workstation/` on
  `!isServer`, a workstation-only option or home-manager; `common/` has no host
  gate. A module that has parts for several roles is split into one file per
  role, same category under each root (`common/networking/openssh.nix` +
  `server/networking/openssh.nix`), each holding only what its role adds.
- **SSH:** workstations run no sshd; reach the Linux ones through Tailscale SSH
  (`workstation/networking/tailscale.nix` runs `tailscale set --ssh`; the
  `--ssh` up-flag only reaches servers' autoconnect). Servers
  run hardened sshd (no passwords, root `prohibit-password`), port 22 open, and
  carry the break-glass root key (`server/users/`).
- **macOS-only options are `darwin.*`** (`darwin.debloat`,
  `darwin.thermalforge.enable`, `darwin.homebrew.removeUndeclared`).
- **How a module turns itself off:**
  - Platform: `lib.optionalAttrs hostPlatform.isLinux` / `isDarwin` around the
    whole module, not `mkIf` (options that don't exist on the other platform
    error even under `mkIf false`).
  - Anything else (host type, an enable option): `config = lib.mkIf <cond> { … };`.
    Workstation-only modules use `lib.mkIf (!hostPlatform.isServer)`.
  - Both together:
    ```nix
    lib.optionalAttrs hostPlatform.isLinux {
      config = lib.mkIf (!hostPlatform.isServer) { … };
    }
    ```
  - Feature modules declare `options.<category>.<module>.enable` and wrap their
    config in `lib.mkIf config.<category>.<module>.enable` (see
    `docs/modules.md`).
- **Host files are thin:** identity (`system`, `user`, `type`, `tags`,
  `channel`, `fleet`), which modules/categories are enabled (`options`), and a
  few per-host values in `config`. No package lists, casks or macOS settings in
  host files; shared modules are the defaults.
- **Never merge attrsets with `//` when both sides can share a top-level key**
  (`users`, `home`, `nix`, `networking`, …): `//` is shallow and silently drops
  the left side. Use `lib.mkMerge`.
- **Apps** live in cross-platform categories under `modules/workstation/apps/`
  (`workstation.apps.<category>.enable`, single apps off with
  `workstation.apps.<category>.<app>.enable = false`); each app maps to nixpkgs
  on Linux and to nixpkgs or a Homebrew cask on darwin.
- **LSPs come from nixvim** (`inputs.nixvim`); don't add language servers as
  packages.
- **Formatting:** RFC-style nixfmt from the repo's nixpkgs (the nixfmt on PATH
  may be old):
  `$(nix build --no-link --print-out-paths --inputs-from . nixpkgs#nixfmt)/bin/nixfmt <files>`.
  Rust: `cargo fmt`; frontend: the repo's TypeScript settings.
- **No git worktrees.** Work in the checkout.
- **The user often has uncommitted work in the tree.** Never stash, reset or
  commit it. Commit only your own paths: `git commit -m "…" -- <paths>`.
- Commit messages: conventional style (`fix(scope): …`, `feat(lodestar): …`), no
  `Co-Authored-By` or other AI attribution trailer.
- Ask before pushing unless the user said to push.

## Branches and pushing

- `unstable`: work lands here; workstations follow it. `stable`: servers follow
  it; GitHub default branch. `main` is no longer used.
- Repo: `https://github.com/Waayway/nixos-config` (public; anonymous fetch).
- The active `gh` account may lack push rights. Push with the `Waayway` token:
  ```sh
  git -c credential.helper= -c 'credential.helper=!f(){ echo username=Waayway; echo "password=$(gh auth token -u Waayway)"; }; f' push origin HEAD:unstable
  ```
- Servers get changes by promoting `unstable` to `stable` (dashboard or
  `lodestar promote --yes`) and applying through Lodestar (`docs/lodestar.md`).

## Verifying changes

New files must be `git add`ed before the flake can see them.

```sh
# every host evaluates (run all five after touching shared modules or lib/)
nix eval .#nixosConfigurations.hermes.config.system.build.toplevel.drvPath
nix eval .#nixosConfigurations.hephaestus.config.system.build.toplevel.drvPath
nix eval .#nixosConfigurations.nixos-manager.config.system.build.toplevel.drvPath
nix eval .#darwinConfigurations.atlas.system.drvPath
nix eval .#darwinConfigurations.apollo.system.drvPath
nix flake check --no-build --keep-going
# check a single option on a host
nix eval .#nixosConfigurations.nixos-manager.config.services.greetd.enable
```

- Derivation hashes change with every commit (`system.configurationRevision`
  embeds the git revision), so compare options, not `drvPath`s, to show a change
  doesn't affect a host.
- This Mac (atlas) has no Linux builder. Build Linux things on nixos-manager
  (next section). Darwin builds run locally:
  `nix build .#darwinConfigurations.atlas.system --no-link`.

## Linux builder: nixos-manager

`ssh -J pve manager@10.0.10.170` (key `~/.ssh/proxmox_vms_rsa`; also
`nixos-manager` on the tailnet). Flakes on, `manager` is a trusted Nix user, KVM
available (VM tests run), passwordless sudo. Its `~/.flake` is a clean checkout
of `stable` that the Lodestar agent manages: don't build or edit there. To build
another revision, ship it as a git bundle to a scratch clone:

```sh
git bundle create /tmp/b.bundle <branch>
scp -o ProxyJump=pve /tmp/b.bundle manager@10.0.10.170:/tmp/b.bundle
ssh -J pve manager@10.0.10.170 'rm -rf ~/build && git clone -q -b <branch> /tmp/b.bundle ~/build && cd ~/build && nix build --no-link -L .#nixosConfigurations.hermes.config.system.build.toplevel'
```

Rust builds are slow there (4 cores): minutes, not seconds.

## Lodestar (fleet manager)

The fleet manager is its own flake, `github:Waayway/lodestar` (input
`lodestar`; local clone `~/lodestar`). This repo only holds its values:
`modules/common/lodestar/` (agent on `fleet.member` hosts) and `modules/server/lodestar/` (server defaults) and the
nixos-manager host file. See `docs/lodestar.md` (where values live, enrolling a
host, open items). Rust/frontend work, its dev shell, demo and VM test happen in
the lodestar repo, not here; after a lodestar change, `nix flake update
lodestar` here.

## Gotchas

- **Hyprland and Quickshell configs are plain files, live-linked.**
  `~/.config/hypr` → `modules/workstation/desktop/hyprland/config/` (Lua +
  hypridle/hyprlock/hyprpaper `.conf`), `~/.config/quickshell` →
  `modules/workstation/desktop/quickshell/config/` (QML bar + notifications),
  via `mkOutOfStoreSymlink`. Edit, then `hyprctl reload` / Quickshell reloads
  itself; no switch. Check Lua with
  `Hyprland --verify-config -c ~/.config/hypr/hyprland.lua` and
  `hyprctl configerrors`. Colours: `tools/color.nix` (Tokyo Night Night) →
  `~/.config/theme/colors.{lua,conf,json}` (`desktop/theme_home.nix`). Monitors
  and the "primary" monitor: `hyprland/config/lua/monitors.lua` +
  `monitor_policy.lua` (`docs/plans/2026-10-27-monitor-management-design.md`).

- **Servers vs. workstations:** `type = "server"` sets `hostPlatform.isServer`.
  Desktop, sound, printing, power-profile and Flatpak modules are gated on
  `!isServer`, as are the dev toolchains. GPUs come from nixos-hardware profiles
  (`hardware.profiles = [ "common-gpu-intel" ]` in prod's host file); the ROCm/LACT
  extras on hermes and hephaestus are `hardware.amdgpu.extras.enable`.
- **Proxmox VMs** (`useDefaultHardware = true`) boot BIOS + GRUB from a single
  ext4 root labelled `nixos` (`modules/server/proxmox/proxmox-guest.nix` sets
  `bootloader = "grub"`; the repo default is systemd-boot). A host file's
  `netInterface = { ip; prefixLength; }` pins its LAN address via
  systemd-networkd.
- **Switching a VM over SSH:** prefer `nixos-rebuild boot` + reboot when the
  network config changes; the previous generation stays in GRUB, and `pve`'s
  console is the fallback.
- **Secrets (opnix):** servers fetch secrets from the 1Password vault
  **Homelab** with the read-only service account `opnix-homelab`; its token is
  the one bootstrap secret per server, placed once with `sudo opnix token set`
  (`/etc/opnix-token`; the token is in Thijs's Personal vault). A module
  declares `services.onepassword-secrets.secrets.<name>.reference =
  "op://Homelab/<item>/<field>"` and reads
  `config.services.onepassword-secrets.secretPaths.<name>`; item names are the
  contract between repo and vault. Workstations have no opnix. Without a token
  or without network, opnix keeps the files it already has; a switch that
  can't reach 1Password ends with exit 4 (`opnix-secrets` failed) although the
  generation is active. VMs need `cpu: host` (the SDK's WebAssembly core is
  20× slower without SSE4.1). Create items with the CLI:
  `op --account KVKXJLIAFVBK5GYLWVS37CJCTE item create --vault Homelab …`.
- **Private GitHub repos on servers:** `modules/server/secrets/github.nix` hands every server the
  fine-grained read-only token from the 1Password item `github-readonly` (field `credential`) through
  an `/etc/gitconfig` credential helper and an `ssh://git@github.com/` to https rewrite, so a flake
  input like `git+ssh://git@github.com/<org>/<private-repo>` evaluates on servers. Apply it to every
  server before promoting a commit that adds a private input. Renew the token yearly.
- **nix-darwin activation order:** system settings → Homebrew →
  post-activation → home-manager. If Homebrew fails, home-manager never runs.
  ThermalForge compiles from source and needs the full Xcode app. Writing
  `com.apple.universalaccess` needs Full Disk Access for the terminal.
- **NFS automounts must not have an idle timeout** (`x-systemd.idle-timeout`) on
  hosts with containers: the host sees the mount as idle (containers hold their own
  bind in their mount namespace), the automount expires, the mount unit stops and
  everything with `RequiresMountsFor` is stopped with it (prod, 2026-10-19; fixed in
  `modules/server/homelab/storage.nix`).
- **The opnix trust credential is `tag:nixos`.** In the Tailscale policy `tag:nixos`
  owns itself, and `tag:router`, `tag:prod`, `tag:manager`, `tag:fleet`, `tag:identity`, `tag:cache` are owned by
  `tag:nixos`; a new host tag must be added to `tagOwners` with `tag:nixos` as owner,
  or the host cannot join.
- **Small VMs and building:** every host builds its own system, including Lodestar's
  Rust packages (no binary cache for them). identity and router got 4 GB on 2026-10-29
  (2 GB was OOM-killed evaluating, "interrupted"); the 16 GB disks of router, identity
  and monitor fill up on failed builds, so Nix collects garbage below 1 GiB free
  (`modules/server/proxmox/disk-space.nix`). If a host can't build its own system,
  build it on nixos-manager from `stable` and from atlas `nix copy --no-check-sigs
  --from ssh-ng://manager@10.0.10.170 --to ssh-ng://<user>@<ip> <path>`; a Lodestar
  apply then finds everything built.
- **NixOS maps a machine's own hostname to `127.0.0.2`** in `/etc/hosts`.
  Anything that resolves "itself" by name gets loopback, not its Tailscale IP.
- **git as root on a user's repo** fails with "dubious ownership"; run git as
  the repo's owner (`su - <user> -c 'git …'`).
- **Tailscale tags replace a device's user identity.** Keep personal laptops
  untagged; tag unattended machines. Tags must be in the policy's `tagOwners`.
- **Shell on atlas:** zsh (no word-splitting of `$VAR`; use arrays), GNU `sed`
  (`sed -i` without `''`).
