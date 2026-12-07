# Odoo 19 Community (invoicing) on the app-hosting node, behind this host's public
# Traefik (`hosting.traefik.public`), with PostgreSQL beside it on the same machine.
# Plan: docs/plans/2026-11-30-odoo-mail-peppol-design.md; the OCA addons and the
# Odoo package are in odoo/addons.nix, the Oteny community addons in
# odoo/oteny.nix, the operator's manual in docs/odoo.md. NixOS only.
#
# Shape of the deployment (Odoo's own "deploy" documentation for a single database
# behind a proxy): `proxy_mode` on, HTTP and the gevent/websocket worker bound to
# loopback only, the database manager off (`list_db = false`) and `dbfilter` nailed to
# the one database, so the public hostname serves exactly one Odoo.
#
# The admin password never enters the store. nixpkgs' odoo module renders
# `settings` into a store file and points ODOO_RC at it, so a password put there would
# be world-readable in /nix/store. Odoo 19 reads every file-loadable setting from
# `ODOO_<SETTING>` as well and the environment beats the config file
# (odoo/tools/config.py: `env_name` per option, and `options` is a ChainMap with the
# environment above the file), so the password is handed to the unit as a systemd
# credential (read by PID 1, which keeps working with the module's DynamicUser) and
# exported by a wrapper around Odoo. A missing or empty credential fails the start
# rather than falling back to Odoo's built-in default ("admin").
#
# Memory on hestia (3.8 GB and 4 GB swap, shared with ~0.75 GB of base system,
# PostgreSQL and later Stalwart): `MemoryMax` (the option below) is the hard ceiling on
# Odoo's cgroup and `OOMScoreAdjust` makes the kernel pick Odoo, never PostgreSQL,
# should the machine itself run out. Odoo's own `limit_memory_*` are a second, finer
# net: they are compared against *virtual* memory per worker
# (odoo/service/server.py: `memory_info` returns `vms` on Linux, and
# `limit_memory_hard` becomes RLIMIT_AS), so they cannot replace the cgroup limit -
# they recycle a worker whose address space keeps growing before it can get there.
{
  config,
  lib,
  pkgs,
  hostPlatform,
  ...
}:
let
  cfg = config.hosting.odoo;
  secretPaths = config.services.onepassword-secrets.secretPaths;

  # One database, named like the role nixpkgs' odoo module creates.
  database = "odoo";
  httpPort = 8069;
  geventPort = 8072;
  mib = 1024 * 1024;

  addons = cfg.ocaAddons ++ cfg.otenyAddons ++ cfg.addons;

  start = pkgs.writeShellScript "odoo-start" ''
    set -euo pipefail
    admin_passwd_file="$CREDENTIALS_DIRECTORY/adminPassword"
    if [ ! -s "$admin_passwd_file" ]; then
      echo "odoo: $admin_passwd_file is missing or empty; not starting with Odoo's default password" >&2
      exit 1
    fi
    ODOO_ADMIN_PASSWD=$(cat "$admin_passwd_file")
    export ODOO_ADMIN_PASSWD
    exec ${lib.getExe' cfg.package "odoo"} "$@"
  '';
in
lib.optionalAttrs hostPlatform.isLinux {
  options.hosting.odoo = {
    enable = lib.mkEnableOption "Odoo 19 Community with PostgreSQL, served by this host's public Traefik";

    host = lib.mkOption {
      type = lib.types.str;
      default = "odoo.vanwaaijproductions.com";
      description = ''
        The public hostname. It becomes `hosting.traefik.public.sites.odoo.host`, so
        its certificate comes from Let's Encrypt over HTTP-01 and the name needs an A
        record to this host before the first start.
      '';
    };

    workers = lib.mkOption {
      type = lib.types.ints.positive;
      default = 2;
      description = ''
        Odoo's prefork HTTP workers. Two on a two-vCPU machine: Odoo's deployment
        guide sizes workers by CPU, and each worker is a full Python process, so more
        of them would cost memory this host does not have. Must stay above 0, or Odoo
        runs single-process and never starts the gevent worker the websocket needs.
      '';
    };

    memoryMax = lib.mkOption {
      type = lib.types.str;
      default = "2G";
      description = ''
        `MemoryMax` of odoo.service. 2 G of hestia's 3.8 GB: about 0.75 GB is already
        in use by the base system, PostgreSQL wants some 0.4 GB with the settings
        below and Stalwart about 0.3 GB, which leaves roughly this much. Odoo's
        master, two workers and the cron thread fit in it; past it the kernel kills
        inside this cgroup instead of hunting over the whole machine.
      '';
    };

    addons = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [ ];
      example = lib.literalExpression "[ pkgs.odoo_enterprise ]";
      description = ''
        Extra addon directories, after the pinned OCA ones in
        `hosting.odoo.ocaAddons`. Each is a directory that *contains* module
        directories, as Odoo's `addons_path` expects.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.hosting.traefik.public.enable;
        message = ''
          hosting.odoo needs hosting.traefik.public.enable: the site
          ${cfg.host} is served by this host's public entrypoints, and Odoo
          itself only listens on loopback.
        '';
      }
    ];

    # odoo19 depends on PyPDF2, which nixpkgs marks insecure (CVE-2026-27024,
    # -27025, -27628, -27888, -28351: all parser denial-of-service issues in a
    # library its upstream abandoned for `pypdf`). Odoo 19 imports PyPDF2
    # directly, so there is no way around it short of patching Odoo; what it
    # parses are the PDFs this instance is given. Narrow on purpose: the exact
    # version, so a nixpkgs bump breaks the evaluation and the decision is taken
    # again rather than inherited.
    nixpkgs.config.permittedInsecurePackages = [ "python3.12-pypdf2-3.0.1" ];

    services.odoo = {
      enable = true;
      inherit (cfg) package;
      inherit addons;
      # Traefik is the proxy; `domain` would pull in nginx.
      domain = null;
      # Create the database on the first start, without demo data, so a fresh
      # host comes up with a usable (empty) Odoo rather than an error page.
      autoInit = true;
      autoInitExtraFlags = [ "--without-demo=all" ];

      settings.options = {
        # Behind Traefik: trust the forwarded headers, and listen nowhere else.
        proxy_mode = true;
        http_interface = "127.0.0.1";
        http_port = httpPort;
        gevent_port = geventPort;

        # One database, and no way to make another over HTTP.
        list_db = false;
        db_name = database;
        dbfilter = "^${database}$";

        # Peer authentication over PostgreSQL's unix socket, as the service user.
        db_host = "/run/postgresql";
        db_user = "odoo";
        # Per process (workers, gevent, cron), against max_connections below.
        db_maxconn = 8;

        inherit (cfg) workers;
        # One cron thread is plenty for one user's invoicing, and it is a thread
        # in the master process: two would double the master's working set.
        max_cron_threads = 1;

        # Virtual memory per worker (see the header): a worker over the soft
        # limit is recycled after its current request, the hard limit is its
        # RLIMIT_AS. Odoo's defaults (2048/2560 MiB) are a bad fit next to a 2 G
        # cgroup. Measured in the VM test (`ps -o vsz`, with auth_oidc,
        # l10n_nl_tax_statement, report_xlsx and their dependencies loaded -
        # 52 modules - while /web/login was served): HTTP worker 226 and
        # 228 MiB, cron worker 226 MiB, the gevent process 194 MiB, the master
        # 154 MiB, and 273 MiB for the whole cgroup. So the soft limit sits
        # about five times above a worker on an empty database; that headroom is
        # deliberate, because Odoo's caches grow with the data and a limit near
        # the measurement would recycle a worker on every heavier request. The
        # test prints these numbers on each run, so the margin stays visible.
        limit_memory_soft = 1280 * mib;
        limit_memory_hard = 1536 * mib;
        # PDF invoices and the BTW statement are slower than Odoo's 60/120 s
        # defaults on two shared vCPUs.
        limit_time_cpu = 120;
        limit_time_real = 240;

        # nixpkgs' module writes this one with every path shell-quoted, which
        # Odoo 19 cannot read: `_check_addons_path` normalises each entry and
        # skips what is not a directory, with a warning, so the addons would
        # silently not be there. The quoting is harmless for Odoo's own addons,
        # which it finds through its package, not through this setting.
        addons_path = lib.mkForce (lib.concatMapStringsSep "," toString addons);
      };
    };

    systemd.services.odoo = {
      serviceConfig = {
        # The wrapper (see the header) puts the admin password in the
        # environment; everything else comes from the store-rendered odoo.cfg
        # that nixpkgs' module points ODOO_RC at.
        ExecStart = lib.mkForce "${start}";
        LoadCredential = [ "adminPassword:${secretPaths.odooAdminPassword}" ];

        Restart = "always";
        RestartSec = "10s";
        # The first start creates the database and installs `base`, which takes
        # minutes on this machine; the default 90 s would kill it half-way.
        TimeoutStartSec = "15min";
        # A worker killed by the cgroup limit is the master's business, not a
        # reason to stop the service.
        OOMPolicy = "continue";

        MemoryMax = cfg.memoryMax;
        # Odoo is the expendable one: PostgreSQL below asks the kernel to spare
        # it, and a lost worker costs a request while a lost database costs the
        # invoices.
        OOMScoreAdjust = 500;

        # Hardening. Odoo needs its state directory, /tmp (private), the
        # PostgreSQL socket and the network, nothing else. MemoryDenyWriteExecute
        # is deliberately *not* set: wkhtmltopdf renders the invoices with
        # QtWebKit, whose JavaScript engine needs writable executable pages.
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectProc = "invisible";
        ProtectClock = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectControlGroups = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        CapabilityBoundingSet = [ "" ];
        AmbientCapabilities = [ "" ];
        # AF_NETLINK: glibc's getaddrinfo asks the kernel for the host's
        # addresses before it resolves anything.
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
          "AF_NETLINK"
        ];
        SystemCallArchitectures = "native";
        SystemCallFilter = [ "@system-service" ];
        UMask = "0077";
      };
      unitConfig = {
        # Five restarts in five minutes and it stays down, so a broken Odoo does
        # not keep the machine busy.
        StartLimitBurst = 5;
        StartLimitIntervalSec = 300;
      };
    };

    # Read by PID 1 for the credential above, hence root-owned.
    services.onepassword-secrets.secrets.odooAdminPassword = {
      reference = "op://Homelab/odoo-admin/password";
      mode = "0400";
      owner = "root";
      services = [ "odoo" ];
    };

    # nixpkgs' odoo module already turns PostgreSQL on and creates the `odoo`
    # database and role (owner); only the version pin, the size of the thing and
    # its OOM protection are ours.
    services.postgresql = {
      # The default follows system.stateVersion, so pin it: a database this host
      # restores dumps into must not change major version behind our back (that
      # needs pg_upgrade and a maintenance window).
      package = pkgs.postgresql_17;
      settings = {
        # Tuned for 3.8 GB shared with Odoo, not for a dedicated database host:
        # the usual 25 %/75 % rules would claim the whole machine.
        shared_buffers = "256MB";
        effective_cache_size = "768MB";
        maintenance_work_mem = "64MB";
        work_mem = "8MB";
        # Odoo opens db_maxconn per process; the rest is headroom for pg_dump,
        # psql and the restore work during the migration.
        max_connections = 64;
      };
    };

    systemd.services.postgresql.serviceConfig.OOMScoreAdjust = -500;

    # Who may sign in (Kanidm group `odoo-users`) and the OAuth2 client behind the
    # "Log in with vanwaaij.com" button on Odoo's login page. The Odoo side is state
    # in its database, entered once by hand: the provider `vanwaaij.com` with flow
    # "OpenID Connect (authorization code flow)", the endpoints of
    # `id.vanwaaij.com` and the secret from 1Password `kanidm-oauth2-odoo`
    # (scripts/kanidm-oauth2-secret.sh) - docs/odoo.md has the exact values and the
    # first-login bootstrap.
    #
    # `/auth_oauth/signin` is Odoo's one callback: core `auth_oauth`'s controller,
    # and the same URL `auth_oidc` sends as `redirect_uri` when it swaps the code
    # for tokens (models/res_users.py).
    #
    # `legacyCrypto`: `auth_oidc` validates the id_token with RS256 only, Kanidm
    # signs with ES256 unless told otherwise. No group or role mapping, so three
    # scopes are enough - who may sign in is decided by the scope map existing at
    # all, and `preferred_username` is only a fallback for a human reading the logs
    # (auth_oidc matches a user on the `sub` claim, which is the Kanidm UUID).
    homelab.access.odoo = {
      members = [ "thijs" ];
      oidc = {
        originUrls = [ "https://${cfg.host}/auth_oauth/signin" ];
        originLanding = "https://${cfg.host}/";
        preferShortUsername = true;
        legacyCrypto = true;
        scopes = [
          "openid"
          "email"
          "profile"
        ];
      };
    };

    # The public site: Odoo on 8069, the websocket on the gevent worker, and no
    # database manager from the internet (it is off in Odoo as well - two locks on
    # the same door, because this one is reachable from the whole internet).
    hosting.traefik.public.sites.odoo = {
      inherit (cfg) host;
      backend = "http://127.0.0.1:${toString httpPort}";
      pathPrefixes."/websocket" = "http://127.0.0.1:${toString geventPort}";
      denyPathPrefixes = [ "/web/database" ];
      probePaths = [ "/web/login" ];
    };
  };
}
