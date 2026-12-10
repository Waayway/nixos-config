{
  config,
  lib,
  pkgs,
  hostPlatform,
  ...
}:
# Backups of the app-hosting node's own data (hestia: Odoo and mail) to a Hetzner
# Storage Box, through the fleet's restic module (modules/server/backup/restic.nix) but
# with a sub-account, an SSH key and a repository **of its own**. That separation is the
# point, not a detail: this host is internet-facing, and a key that can write to the
# homelab's repository can also delete from it. The homelab's repositories, Storage Box
# values and Backrest hang on `backup.restic.homelab.enable` (default `truenas.enable`),
# so they are off here and the two never meet.
#
# What one snapshot holds (restore runbook: docs/hestia-restore.md):
#
#   - `pg_dump -Fc` of every database PostgreSQL is told to create on this host - Odoo's
#     and Stalwart's - taken as the `postgres` user into a private staging directory
#     before restic runs (`local.prepare`, the one extension this needed from the shared
#     module). A dump, not the data directory: a file copy of a running PostgreSQL is
#     not a backup, and Stalwart keeps *everything* in its database (mailboxes included,
#     `docs/mail.md`), so this one file is the mail server's whole state bar the DKIM key.
#   - Odoo's filestore (`data_dir`): the attachments and generated PDFs that live beside
#     the database, useless without it and it incomplete without them.
#   - Stalwart's state outside PostgreSQL: the DKIM directory, i.e. the private key the
#     published DNS record belongs to. Losing it means publishing a new record and
#     waiting for caches; it is 2 KB, so it rides along.
#
# Deliberately not in it: the exported TLS pair under Stalwart's `tls/` and Traefik's
# `acme.json` (Let's Encrypt re-issues both in seconds on a fresh host, and a backup of
# private keys for public names is a liability), the Nix store (it is rebuilt from the
# flake), and PostgreSQL's data directory itself (the dumps are the backup).
#
# The order matters and is not accidental: the dumps are written first, so restic reads
# the filestore *after* the database snapshot was taken. An attachment created in between
# is then in the filestore without a row in the dump - which Odoo never notices - rather
# than a row whose file is missing, which it does.
let
  cfg = config.hosting.backup;
  inherit (lib) mkOption types;

  # The owner has not created the sub-account yet, so these have no defaults and the
  # backup simply does not exist until all three are set (see the assertion).
  sb = cfg.storageBox;
  haveStorageBox = sb.user != null && sb.host != null && sb.hostKey != null;

  # Odoo's `data_dir` as the service really gets it (nixpkgs' module puts it under
  # /var/lib/private because of DynamicUser), read from the setting rather than written
  # out again here. Absent when Odoo is not enabled on this host.
  odooFilestore = config.services.odoo.settings.options.data_dir or null;
  # mail.nix generates the key into `<dataDir>/dkim/<selector>.key`. Not read
  # from `services.stalwart.dataDir` any more (slice E1: mail.nix stopped using
  # that nixpkgs module and its `dataDir` option has no value without
  # `services.stalwart.stateVersion` being set) - `/var/lib/stalwart` is
  # mail.nix's own hardcoded dataDir, not currently exposed as an option.
  dkimDir = "/var/lib/stalwart/dkim";

  prepare = pkgs.writeShellApplication {
    name = "hosting-backup-prepare";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux # setpriv
      config.services.postgresql.package # pg_dump, pg_restore
    ];
    text = ''
      # No apostrophe in this message: bash parses quotes inside a parameter
      # expansion, so an unmatched one here is a syntax error in the whole script.
      # `writeShellApplication` catches that at build time rather than at 03:30.
      stage=''${1:?the staging directory is the first argument to this script}
      # Nothing under $stage may be readable by anyone but root: these dumps are the
      # invoices and the mailboxes.
      umask 0077

      dump() {
        db=$1
        # pg_dump as `postgres` (peer authentication over the unix socket, so there is
        # no password anywhere), but *root* opens the output file: the staging directory
        # is root-only, postgres could not create a file in it, and the dump never
        # exists with wider permissions for even a moment.
        setpriv --reuid=postgres --regid=postgres --clear-groups \
          pg_dump --host=${cfg.socketDirectory} --no-password --format=custom "$db" \
          >"$stage/$db.dump"
        # A dump that cannot be read back is not a backup. `--file=/dev/null` makes
        # pg_restore decompress every data block and throw the SQL away, so this
        # catches a truncated file ("could not read from input file: end of file")
        # and a corrupted one ("could not uncompress data: incorrect data check")
        # before restic ever snapshots it, and fails the run. Measured, because the
        # obvious `--list` does **not**: the table of contents sits at the start of a
        # custom-format archive, so listing a dump cut in half still succeeds. It
        # costs decompressing the archive once, which for these databases is
        # milliseconds.
        pg_restore --file=/dev/null "$stage/$db.dump"
        echo "dumped $db ($(stat -c %s "$stage/$db.dump") bytes), readable end to end"
      }

      ${lib.concatMapStringsSep "\n" (db: "dump ${lib.escapeShellArg db}") cfg.databases}
    '';
  };
in
lib.optionalAttrs hostPlatform.isLinux {
  options.hosting.backup = {
    enable = lib.mkEnableOption "nightly restic backups of this host's own data to its own Storage Box repository";

    repository = mkOption {
      type = types.str;
      default = "hestia";
      description = ''
        Name of the restic repository, which is also the sub-directory on the Storage
        Box (`restic/<name>`), the unit name (`restic-<name>.service`), the restore
        wrapper on PATH (`restic-<name>`) and, through the shared module's default, the
        1Password item holding the repository password (`restic-<name>`).
      '';
    };

    storageBox = {
      user = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "u592252-sub5";
        description = ''
          The Storage Box **sub-account** for this host (`uXXXXXX-subN`). No default:
          the owner creates the sub-account, and until all three of user, host and
          hostKey are set this module configures nothing at all
          (`docs/hestia-odoo-mail-owner-tasks.md`). It must not be the sub-account the
          homelab's repositories use.
        '';
      };
      host = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "u592252-sub5.your-storagebox.de";
        description = "The sub-account's host name. No default, see `user`.";
      };
      port = mkOption {
        type = types.port;
        default = 23;
        description = "SSH port of the Storage Box (Hetzner's SFTP port, not 22).";
      };
      hostKey = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          The Storage Box's SSH host key as `<type> <base64>`, so the backup never
          trusts an unknown host. Read it once with
          `ssh-keyscan -p 23 -t ed25519 <host>` and check it against the fingerprint
          Hetzner shows in the console. A public key, not a secret.
        '';
      };
      keyReference = mkOption {
        type = types.str;
        default = "op://Homelab/storagebox-hestia/private key?ssh-format=openssh";
        description = ''
          opnix reference to the SSH private key for this host's sub-account. A
          different key from the homelab's (`storagebox-backup`) on purpose: that is
          what keeps this host out of the homelab's repositories.
        '';
      };
    };

    healthchecksReference = mkOption {
      type = types.str;
      default = "op://Homelab/healthchecks-hestia-backup/url";
      description = ''
        opnix reference to the ping URL of this host's own Healthchecks check
        (`https://hc-ping.com/<ping key>/homelab-hestia-backup`). The check itself is
        declared in `modules/server/monitoring/alerts.nix` and has no Prometheus rule:
        the backup run pings it directly, so a run that never happens is noticed by the
        check going down rather than by nothing happening.
      '';
    };

    databases = mkOption {
      type = types.listOf types.str;
      default = config.services.postgresql.ensureDatabases;
      defaultText = lib.literalExpression "config.services.postgresql.ensureDatabases";
      description = ''
        PostgreSQL databases to dump. Every database this host is told to create, by
        default, so a new app on the host is backed up by being declared rather than by
        being remembered here.
      '';
    };

    socketDirectory = mkOption {
      type = types.str;
      default = "/run/postgresql";
      description = ''
        Directory of PostgreSQL's unix socket, which `pg_dump` connects to as the
        `postgres` user. The same path the Odoo and mail modules give their services, so
        there is one answer to "where is the database" on this host.
      '';
    };

    paths = mkOption {
      type = types.listOf types.str;
      default =
        lib.optional (config.hosting.odoo.enable && odooFilestore != null) odooFilestore
        ++ lib.optional config.hosting.mail.enable dkimDir;
      defaultText = lib.literalExpression ''
        Odoo's `data_dir` when `hosting.odoo.enable`, plus Stalwart's `dkim` directory
        when `hosting.mail.enable`.
      '';
      description = ''
        Directories backed up as files, beside the dumps. The default follows what the
        host actually runs: turning off Odoo or mail removes its data from the backup
        instead of leaving a path that fails every night.
      '';
    };

    extraPaths = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = ''
        More directories backed up as files, added to `paths`. Exists so a host can add
        data (an app run by hand, say) without replacing the default list, which follows
        what the host runs.
      '';
    };

    sqlite = mkOption {
      type = types.attrsOf types.str;
      default = { };
      example = {
        orakel = "/var/lib/orakel/data/orakel.db";
      };
      description = ''
        SQLite databases by name. Each is copied with `sqlite3 .backup` before restic
        runs, which is safe while the app is writing; copying the file itself in WAL
        mode is not.
      '';
    };

    sqliteAsOwner = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Run each `.backup` as the database file's owner, so a running app never finds
        root-owned `-wal` and `-shm` files next to its database.
      '';
    };

    onCalendar = mkOption {
      type = types.str;
      default = "*-*-* 03:30";
      description = ''
        When the backup runs (systemd calendar, plus the shared module's 10-minute
        random delay). After the homelab's 02:30 run, both because the Storage Box is
        then no longer busy with it and because a failure mail at 03:40 is still a
        night's sleep away from the working day. An hourly backup like orakel's is not
        worth it here: Odoo's working day is a human typing invoices, so the acceptable
        loss is "today's work", not "the last hour's".
      '';
    };

    pruneOpts = mkOption {
      type = types.listOf types.str;
      default = [
        "--keep-daily"
        "14"
        "--keep-weekly"
        "8"
        "--keep-monthly"
        "12"
      ];
      description = ''
        What `restic forget --prune` keeps: two weeks of daily snapshots, two months of
        weekly ones, a year of monthly ones. The year is the one that matters for
        invoicing: a mistake in the books is often only found when the quarter's BTW
        return is prepared, and the monthly snapshots are what make that recoverable.
      '';
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = haveStorageBox;
          message = ''
            hosting.backup.enable needs hosting.backup.storageBox.{user,host,hostKey}:
            the Storage Box sub-account for this host does not exist yet, and a backup
            that silently goes nowhere is worse than none. The steps are in
            docs/hestia-odoo-mail-owner-tasks.md.
          '';
        }
        {
          # The whole reason this module exists instead of a few lines in
          # modules/server/backup/homelab.nix.
          assertion = !config.backup.restic.homelab.enable;
          message = ''
            hosting.backup is for a host with its own Storage Box sub-account; this host
            also has the homelab's repositories (backup.restic.homelab.enable), which
            would give it the homelab's key as well. Pick one.
          '';
        }
        {
          assertion = !haveStorageBox || lib.attrNames config.backup.restic.repos == [ cfg.repository ];
          message = ''
            hosting.backup expects to be the only restic repository on this host, but it
            has ${toString (lib.attrNames config.backup.restic.repos)}. Another
            repository means another password, another retention and another
            Healthchecks check than the ones documented in docs/hestia-restore.md.
          '';
        }
      ];
    })

    # Nothing until the Storage Box exists: `backup.restic` would otherwise be enabled
    # with no repository to write to, and its options are `str`, not `nullOr str`.
    (lib.mkIf (cfg.enable && haveStorageBox) {
      backup.restic = {
        enable = true;
        storageBox = {
          inherit (sb)
            user
            host
            port
            hostKey
            keyReference
            ;
        };
        inherit (cfg) healthchecksReference;
        repos.${cfg.repository} = {
          local = {
            paths = cfg.paths ++ cfg.extraPaths;
            inherit (cfg) sqlite sqliteAsOwner;
            # Nothing to dump on a host without databases (and no PostgreSQL to dump them with).
            prepare = if cfg.databases == [ ] then null else prepare;
          };
          timerConfig.OnCalendar = cfg.onCalendar;
          inherit (cfg) pruneOpts;
          # 2% per nightly run: the repository is small (dumps and a filestore, not a
          # media library), so the whole of it is read through in under two months.
          checkOpts = [ "--read-data-subset=2%" ];
        };
      };
    })
  ];
}
