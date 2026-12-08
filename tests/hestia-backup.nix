# Evaluation check of the backup module (modules/server/hosting/backup.nix) and of the
# one extension it needed from the shared restic module (`local.prepare`,
# modules/server/backup/restic.nix).
#
# hestia enables the backup with its own Storage Box sub-account (sub3). Most of this runs
# on a hestia extended with stand-in Storage Box values (`box`, forced over the real ones),
# which is also the proof that those values are all the module needs.
#
# What it proves, as relationships rather than a second copy of the values:
#
#   - the repository is **not** the homelab's: a different sub-account, a different host,
#     a different SSH key item, a different repository name and a different password item
#     than the ones nixos-manager uses, and this host carries none of the homelab's
#     repositories (which is what keeps an internet-facing host out of them);
#   - what is backed up follows what the host runs: every database PostgreSQL is told to
#     create is dumped - including the one Stalwart stores everything in and the one Odoo
#     uses - Odoo's filestore is backed up at the path the service really uses, the backed
#     up directory really contains the DKIM key the configuration signs with, and turning
#     Odoo or mail off takes its data out of the backup instead of leaving a path that
#     fails every night;
#   - no secret value is rendered anywhere: the three secrets it adds are opnix
#     references read by root at 0400, the host key is a public key, and the unit text
#     holds no `op://`;
#   - retention covers what it claims (a year of months, two weeks of days, no gap
#     between the daily and the weekly window);
#   - the extension is opt-in: nixos-manager's repositories have no prepare script;
#   - a host that does not enable it gets nothing, and enabling it without the Storage
#     Box values fails the evaluation rather than backing up to nowhere.
#
# The asserts run at evaluation: `nix eval .#checks.x86_64-linux.hestia-backup.drvPath`.
# No `builtins.readFile` of a generated path (that is import-from-derivation, which is
# what makes the pre-existing `monitoring` check fail under `nix flake check`), so the
# dump script's text is not read here; what the script does with these values was run
# for real against a throwaway PostgreSQL and a local restic repository instead
# (docs/hestia-restore.md, "Rehearse a restore").
{
  pkgs,
  lib,
  nixosConfigurations,
}:
let
  host = nixosConfigurations.hestia;
  hestia = host.config;
  ok = v: (builtins.tryEval (builtins.deepSeq v v)).success;
  extend = modules: (host.extendModules { inherit modules; }).config;
  sorted = lib.sort (a: b: a < b);
  # hestia as committed, with only the backup switched off: the baseline for what enabling adds.
  hestiaOff = extend [ { hosting.backup.enable = lib.mkForce false; } ];

  # Stand-ins for the sub-account the owner has to create: a host name of the shape
  # Hetzner hands out and a host key of the shape ssh-keyscan prints.
  box = {
    user = "u000000-sub9";
    host = "u000000-sub9.your-storagebox.de";
    hostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPHxTheStorageBoxHostKeyGoesHere0";
  };
  on = extend [
    {
      hosting.backup = {
        enable = true;
        storageBox = lib.mkForce box;
      };
    }
  ];

  cfg = on.hosting.backup;
  restic = on.backup.restic;
  repo = restic.repos.${cfg.repository};
  unit = on.systemd.services."restic-${cfg.repository}";
  timer = on.systemd.timers."restic-${cfg.repository}";
  secrets = on.services.onepassword-secrets;
  pg = on.services.postgresql;
  odoo = on.services.odoo.settings.options;
  mail = on.hosting.mail;
  # mail.nix's own database name and PostgreSQL socket directory (slice E1:
  # Stalwart 1.x has no `services.stalwart.settings` to read these back from
  # any more - everything it is told lives in a runtime-only plan, not a
  # config tree). Both are unexposed `let` constants in that module, mirrored
  # here the same way its own port numbers are in tests/hestia-mail.nix.
  stalwartDatabase = "stalwart";
  stalwartSocketDir = "/run/postgresql";

  # opnix wants camelCase, so the password item follows the repository name: this is the
  # derivation modules/server/backup/restic.nix makes, asserted rather than assumed.
  passwordSecret =
    name: "restic" + lib.toUpper (builtins.substring 0 1 name) + builtins.substring 1 (-1) name;
  # Exactly the secrets that appear because the backup was enabled.
  addedSecrets = lib.filter (n: !(hestiaOff.services.onepassword-secrets.secrets ? ${n})) (
    lib.attrNames secrets.secrets
  );

  # Where the DKIM key really is: mail.nix's prepare script generates it at
  # <dataDir>/dkim/<selector>.key (dataDir is "/var/lib/stalwart", likewise
  # unexposed - see backup.nix's own `dkimDir`, which this mirrors).
  dkimKey = "/var/lib/stalwart/dkim/${mail.dkim.selector}.key";

  # `--keep-daily 14` -> 14.
  keep =
    flag:
    let
      i = lib.lists.findFirstIndex (x: x == flag) null cfg.pruneOpts;
    in
    if i == null then null else lib.toInt (lib.elemAt cfg.pruneOpts (i + 1));

  # The homelab's backup host, for everything this one must not share with it.
  manager = nixosConfigurations.nixos-manager.config;
  managerSecrets = manager.services.onepassword-secrets.secrets;
  # A server that runs neither Odoo nor mail nor backups.
  off = nixosConfigurations.iris.config;
in
# hestia as it is committed: the backup is on, writes to a Storage Box sub-account of
# its own, and that is not the homelab's (the user, host and key item differ from the
# ones nixos-manager uses), so a key stolen from this internet-facing host cannot touch
# the homelab's repository
assert hestia.hosting.backup.enable;
assert hestia.backup.restic.enable;
assert hestia.hosting.backup.storageBox.user != manager.backup.restic.storageBox.user;
assert hestia.hosting.backup.storageBox.host != manager.backup.restic.storageBox.host;
assert lib.hasPrefix "ssh-" hestia.hosting.backup.storageBox.hostKey;
assert hestia.systemd.services ? "restic-${hestia.hosting.backup.repository}";

# with the three values, and nothing else, there is exactly one repository and the whole
# configuration still holds together
assert lib.all (a: a.assertion) on.assertions;
assert restic.enable;
assert lib.attrNames restic.repos == [ cfg.repository ];
assert repo.local.prepare != null;
assert repo.local.paths == cfg.paths ++ cfg.extraPaths;
# the temporary Orakel site: its SQLite database goes through `.backup` (as the file's
# owner, so the running site never meets root-owned -wal files), its uploads are
# copied as files, and the Odoo/mail entries are still there beside them
assert repo.local.sqlite == cfg.sqlite;
assert cfg.sqlite ? orakel;
assert repo.local.sqliteAsOwner;
assert lib.all (p: lib.elem p repo.local.paths) cfg.extraPaths;
assert lib.all (p: lib.elem p repo.local.paths) cfg.paths;
assert cfg.paths != [ ];
# the raw database file is never in the file list: a WAL database copied as a file can be torn
assert lib.all (db: !(lib.elem db repo.local.paths)) (lib.attrValues cfg.sqlite);
# no TrueNAS: this host has none
assert repo.truenas == [ ];
assert !on.truenas.enable;

# it is not the homelab's backup, in every way that matters
assert !restic.homelab.enable;
assert manager.backup.restic.homelab.enable;
assert restic.storageBox.user != manager.backup.restic.storageBox.user;
assert restic.storageBox.host != manager.backup.restic.storageBox.host;
assert restic.storageBox.keyReference != manager.backup.restic.storageBox.keyReference;
assert secrets.secrets.storageBoxKey.reference != managerSecrets.storageBoxKey.reference;
assert restic.healthchecksReference != manager.backup.restic.healthchecksReference;
assert secrets.secrets.healthchecksUrl.reference != managerSecrets.healthchecksUrl.reference;
# different repository names, so even one shared sub-account could not mix the two
assert lib.all (n: !(lib.elem n (lib.attrNames manager.backup.restic.repos))) (
  lib.attrNames restic.repos
);
assert lib.all (n: repo.passwordReference != manager.backup.restic.repos.${n}.passwordReference) (
  lib.attrNames manager.backup.restic.repos
);
# and the homelab host does not gain a unit of this host's repository
assert !(manager.systemd.services ? "restic-${cfg.repository}");

# the extension is opt-in: the homelab's repositories do not use it
assert lib.all (r: r.local.prepare == null) (lib.attrValues manager.backup.restic.repos);

# what is in a snapshot follows what the host runs
assert sorted cfg.databases == sorted pg.ensureDatabases;
assert lib.elem odoo.db_name cfg.databases;
assert lib.elem stalwartDatabase cfg.databases;
assert lib.elem odoo.data_dir cfg.paths;
# the directory backed up for the mail server is the one holding the key it signs with
assert lib.any (p: lib.hasPrefix "${p}/" dkimKey) cfg.paths;
# pg_dump reaches the database over the same socket the two applications use, so there
# is one answer on this host to "where is PostgreSQL"
assert cfg.socketDirectory == odoo.db_host;
assert cfg.socketDirectory == stalwartSocketDir;
# PostgreSQL's own data directory is not in the backup: the dumps are the backup
assert !(lib.any (p: lib.hasPrefix p pg.dataDir) cfg.paths);

# turning a service off takes its data out of the backup, rather than leaving a path
# that fails every night
assert
  !(lib.elem odoo.data_dir
    (extend [
      {
        hosting.odoo.enable = lib.mkForce false;
        hosting.backup = {
          enable = true;
          storageBox = lib.mkForce box;
        };
      }
    ]).hosting.backup.paths
  );
assert
  !(lib.elem odoo.db_name
    (extend [
      {
        hosting.odoo.enable = lib.mkForce false;
        hosting.backup = {
          enable = true;
          storageBox = lib.mkForce box;
        };
      }
    ]).hosting.backup.databases
  );
assert
  !(lib.any (p: lib.hasPrefix "${p}/" dkimKey)
    (extend [
      {
        hosting.mail.enable = lib.mkForce false;
        hosting.backup = {
          enable = true;
          storageBox = lib.mkForce box;
        };
      }
    ]).hosting.backup.paths
  );

# no secret value anywhere: three opnix references, root-only, and the host key is the
# public half
assert lib.length addedSecrets == 3;
assert lib.elem (passwordSecret cfg.repository) addedSecrets;
assert lib.all (n: lib.hasPrefix "op://Homelab/" secrets.secrets.${n}.reference) addedSecrets;
assert lib.all (
  n: secrets.secrets.${n}.owner == "root" && secrets.secrets.${n}.mode == "0400"
) addedSecrets;
assert lib.hasPrefix "ssh-" cfg.storageBox.hostKey;
assert !(lib.hasInfix "PRIVATE" cfg.storageBox.hostKey);
assert !(lib.hasInfix "op://" on.systemd.units."restic-${cfg.repository}.service".text);
assert !(lib.hasInfix "op://" on.systemd.units."restic-${cfg.repository}.timer".text);
# the repository password is a reference the owner creates, named after the repository
assert lib.hasInfix cfg.repository repo.passwordReference;

# retention keeps what the module's description claims, with no gap between the daily
# and the weekly window
assert keep "--keep-daily" >= 14;
assert keep "--keep-monthly" >= 12;
assert keep "--keep-weekly" * 7 >= keep "--keep-daily";
assert repo.pruneOpts == cfg.pruneOpts;
assert repo.checkOpts != [ ];

# the unit: a oneshot with a state directory of its own, after the secrets it reads, and
# the rendered text comes first because that is what forces every definition to merge
assert on.systemd.units."restic-${cfg.repository}.service".text != "";
assert on.systemd.units."restic-${cfg.repository}.timer".text != "";
assert unit.serviceConfig.Type == "oneshot";
assert unit.serviceConfig.StateDirectory == "restic-${cfg.repository}";
assert lib.elem "opnix-secrets.service" unit.after;
assert lib.elem "network-online.target" unit.wants;
# a backup must not be restarted by a switch, and must catch up after downtime
assert !unit.restartIfChanged;
assert timer.timerConfig.OnCalendar == cfg.onCalendar;
assert timer.timerConfig.Persistent == "true";
assert lib.elem "timers.target" timer.wantedBy;
# the restore wrapper is on PATH, which is what the runbook uses
assert lib.any (p: (p.name or "") == "restic-${cfg.repository}") on.environment.systemPackages;

# a server that enables none of this gets none of it
assert !off.hosting.backup.enable;
assert !off.backup.restic.enable;
assert off.hosting.backup.paths == [ ];
assert !(off.systemd.services ? "restic-${cfg.repository}");
assert !(lib.any (lib.hasPrefix "restic") (lib.attrNames off.services.onepassword-secrets.secrets));

# and the negatives: a backup with nowhere to write, or only half a sub-account, does
# not evaluate instead of silently doing nothing
assert
  !(ok
    (extend [
      {
        hosting.backup.storageBox = {
          user = lib.mkForce null;
          host = lib.mkForce null;
          hostKey = lib.mkForce null;
        };
      }
    ]).system.build.toplevel.drvPath
  );
assert
  !(ok
    (extend [
      {
        hosting.backup.storageBox = {
          user = lib.mkForce box.user;
          host = lib.mkForce box.host;
          hostKey = lib.mkForce null;
        };
      }
    ]).system.build.toplevel.drvPath
  );
# and a host that would carry both this repository and the homelab's is refused
assert
  !(ok
    (extend [
      {
        hosting.backup = {
          enable = true;
          storageBox = lib.mkForce box;
        };
        backup.restic.homelab.enable = true;
      }
    ]).system.build.toplevel.drvPath
  );

pkgs.runCommand "hestia-backup" { } "touch $out"
