# Evaluation check of themis, the host that serves Orakel (hosts/servers/themis.nix), as one
# host among the others: what it must agree on with them, and what it must not share.
# The module's own wiring (sites, secrets, staging, the closed production) is tests/hosting-orakel.nix;
# this one is about the host file and the flake around it.
#
# themis evaluates as it is in the host file: the Turnstile site keys and the e-mail allow-lists
# are lines of the `env` field of the vault items, not Nix values, so no stand-in is needed for
# the host. The stand-ins in this file (which live here and nowhere else) are for the twin only:
# the same host with the switch for that turned off.
#
# Relationships, each with a twin in which the same check must fail:
#
#   - the committed host evaluates and gives no Turnstile key or allow-list in Nix; with the
#     switch off it stops for exactly those and for nothing else, and with stand-in values it
#     builds again;
#   - the backend of each instance refuses to start without an allow-list while the instance is
#     closed (staging always, production until `production.open`), read from the module's own
#     option and from the backend's start script; with the switch off there is no such guard;
#   - Cloudflare: Traefik trusts every one of its ranges at both public entrypoints, and the
#     production backend's TRUSTED_PROXIES lists the same set (read from the real unit);
#   - the backup: its own repository (a different folder, unit and password item than hestia's)
#     on the same Storage Box hestia uses; restic reads the folder of the module's own hourly
#     snapshots and the uploads (both taken from the module's units, so a path the module moves
#     moves the backup with it), never a live database and nothing of staging's; the
#     Healthchecks check its ping URL names is declared on the monitor;
#   - the monitor probes every public path themis serves, scrapes it at an address no other host
#     has, and reaches the same monitor hestia does;
#   - no two hosts claim the same public hostname or the same Tailscale Service prefix, and only
#     the host that runs Orakel carries the Orakel module (the private input is read nowhere
#     else).
#
# The asserts run at evaluation: `nix eval .#checks.x86_64-linux.themis-orakel.drvPath`.
{
  pkgs,
  lib,
  tools,
  inputs,
  nixosConfigurations,
}:
let
  host = nixosConfigurations.themis;
  committed = host.config;
  hestia = nixosConfigurations.hestia.config;
  cloudflare = tools.cloudflareRanges { };

  ok = v: (builtins.tryEval (builtins.deepSeq v v)).success;
  sorted = lib.sort (a: b: a < b);
  passes = c: lib.all (a: a.assertion) c.assertions;
  extend = modules: (host.extendModules { inherit modules; }).config;

  # Stand-ins for the Turnstile keys and allow-lists, for the twin with the switch off. Not in the
  # host file, by design; forced, so the check says the same whatever the host file holds.
  ownerValues = lib.mapAttrsRecursive (_: lib.mkForce) {
    hosting.orakel = {
      production = {
        turnstileSiteKey = "1x00000000000000000000AA";
        emailAllowlist = [ "tester@example.org" ];
      };
      staging = {
        turnstileSiteKey = "1x00000000000000000000AA";
        emailAllowlist = [ "tester@example.org" ];
      };
    };
  };
  themis = committed;
  plus = m: extend [ m ];
  # The host with the switch off: the four values are demanded in Nix again.
  switchOff = {
    hosting.orakel.valuesInEnvironmentFile = lib.mkForce false;
  };
  withoutSwitch = plus switchOff;
  withoutSwitchWithValues = extend [
    switchOff
    ownerValues
  ];

  # ---- the guard against a closed site without an allow-list --------------------------------
  # The backend refuses to start without an allow-list exactly while the instance is closed (its
  # scheduler is off); the guard is in the start script the unit runs, so a guarded unit starts
  # another script than a plain one.
  startOf = c: unit: c.systemd.services.${unit}.serviceConfig.ExecStart;
  guardWhileClosed =
    c:
    lib.all (i: i.emailAllowlistRequired == !i.schedulerEnabled) (
      [ c.services.orakel ]
      ++ lib.attrValues (lib.filterAttrs (_: i: i.enable) c.services.orakel.instances)
    );
  # Does the unit's start script change when the guard is forced off? (`modules` is the variant
  # of the host to look at.)
  startsGuarded =
    modules: unit: optionPath:
    startOf (extend modules) unit
    != startOf (extend (modules ++ [ (lib.setAttrByPath optionPath (lib.mkForce false)) ])) unit;
  productionGuarded =
    modules:
    startsGuarded modules "orakel-backend" [
      "services"
      "orakel"
      "emailAllowlistRequired"
    ];
  stagingGuarded =
    modules:
    startsGuarded modules "orakel-staging-backend" [
      "services"
      "orakel"
      "instances"
      "staging"
      "emailAllowlistRequired"
    ];
  openProduction = {
    hosting.orakel.production.open = true;
  };

  # ---- Traefik and the application agree on who is a proxy --------------------------------
  traefikTrusted =
    c: entry:
    (builtins.fromJSON c.services.traefik.staticConfigFile.value)
    .entryPoints.${entry}.forwardedHeaders.trustedIPs or [ ];
  appTrusted = c: lib.splitString "," c.systemd.services.orakel-backend.environment.TRUSTED_PROXIES;
  cloudflareTrusted =
    c:
    lib.all (
      r: lib.elem r (traefikTrusted c "web") && lib.elem r (traefikTrusted c "websecure")
    ) cloudflare.all
    && lib.all (r: lib.elem r (appTrusted c)) cloudflare.all
    && sorted (traefikTrusted c "web") == sorted (traefikTrusted c "websecure")
    && sorted (lib.filter (r: r != "loopback") (appTrusted c)) == sorted (traefikTrusted c "web");

  # ---- the backup --------------------------------------------------------------------------
  cfg = themis.hosting.backup;
  restic = themis.backup.restic;
  repo = restic.repos.${cfg.repository};
  production = themis.services.orakel;
  staging = themis.services.orakel.instances.staging;

  # What the module itself writes and serves for an instance, read from its real units: the
  # folder its snapshot job is told to write to (the second argument after the script), and the
  # live database and the uploads root its backend is told to use. restic must be given the
  # first and the last, and must never be given the database.
  unitOf = c: name: c.systemd.services.${name};
  snapshotFolder =
    c: unit: lib.elemAt (lib.splitString " " (unitOf c unit).serviceConfig.ExecStart) 2;
  liveDatabase = c: unit: (unitOf c unit).environment.DB_PATH;
  uploadsRoot = c: unit: (unitOf c unit).environment.UPLOADS_ROOT;
  productionStores = c: [
    (snapshotFolder c "orakel-backup")
    (uploadsRoot c "orakel-backend")
  ];
  stagingStores =
    c:
    [
      c.services.orakel.instances.staging.dataDir
      (liveDatabase c "orakel-staging-backend")
      (uploadsRoot c "orakel-staging-backend")
    ]
    ++ lib.optional (c.systemd.services ? orakel-staging-backup) (
      snapshotFolder c "orakel-staging-backup"
    );

  resticPaths = c: c.backup.restic.repos.${c.hosting.backup.repository}.local.paths;
  # `a` is `b` or holds it; `touches` either way round (a folder that holds the other's folder).
  holds = a: b: a == b || lib.hasPrefix "${a}/" b;
  touches = a: b: holds a b || holds b a;
  # Every store of production is read, whole.
  readsAllOfProduction =
    c: lib.all (dir: lib.any (p: holds p dir) (resticPaths c)) (productionStores c);
  readsAnyOfStaging = c: lib.any (dir: lib.any (p: touches p dir) (resticPaths c)) (stagingStores c);
  # A live database is read through a path that is the file, a journal of it, or a folder that
  # holds it; or through restic's own sqlite3 copy of it (`hosting.backup.sqlite`).
  readsLiveDatabase =
    c:
    let
      db = liveDatabase c "orakel-backend";
    in
    lib.any (
      p:
      holds p db
      || lib.any (suffix: lib.hasSuffix suffix p) [
        ".db"
        ".db-wal"
        ".db-shm"
        ".db-journal"
      ]
    ) (resticPaths c)
    || c.backup.restic.repos.${c.hosting.backup.repository}.local.sqlite != { };

  # `op://Homelab/healthchecks-themis-backup/url` -> the check `homelab-themis-backup`.
  checkOf =
    ref:
    "homelab-"
    + lib.removePrefix "healthchecks-" (
      lib.elemAt (lib.splitString "/" (lib.removePrefix "op://" ref)) 1
    );
  monitor =
    (nixosConfigurations.monitor.extendModules {
      modules = [ { homelab.monitoring.server.healthchecks.enable = lib.mkForce true; } ];
    }).config;
  checkSlugs = map (c: c.slug) (
    builtins.fromJSON monitor.systemd.services.healthchecks-sync.environment.CHECKS
  );
  # Every backup that pings Healthchecks has its check declared on the monitor.
  pingedChecksExist =
    configs:
    lib.all (c: lib.elem (checkOf c.hosting.backup.healthchecksReference) checkSlugs) (
      lib.filter (c: c.hosting.backup.enable) configs
    );

  # ---- the monitor -------------------------------------------------------------------------
  job = n: lib.findFirst (j: j.job_name == n) null monitor.services.prometheus.scrapeConfigs;
  publicTargets = lib.concatMap (s: s.targets) (job "public").static_configs;
  probed =
    targets: sites:
    lib.all (s: lib.all (p: lib.elem "https://${s.host}${p}" targets) s.probePaths) (
      lib.attrValues sites
    );
  probesOf = sites: lib.concatMap (s: s.probePaths) (lib.attrValues sites);

  scraped = tools.monitoringTargetsFrom { inherit lib; } { inherit nixosConfigurations; };
  addresses = c: lib.mapAttrsToList (_: t: t.address) c;
  distinct = xs: lib.length (lib.unique xs) == lib.length xs;

  # ---- the flake ---------------------------------------------------------------------------
  publicHosts =
    configs:
    lib.concatMap (c: lib.mapAttrsToList (_: s: s.host) c.hosting.traefik.public.sites) (
      lib.filter (c: c.hosting.traefik.enable && c.hosting.traefik.public.enable) configs
    );
  prefixes =
    configs:
    map (c: c.hosting.traefik.servicePrefix) (lib.filter (c: c.hosting.traefik.enable) configs);
  everyConfig = map (c: c.config) (lib.attrValues nixosConfigurations);
  # A pretend host that claims what themis claims.
  claimsThemisHost = {
    hosting.traefik = {
      enable = true;
      public = {
        enable = true;
        sites.clash = {
          host = themis.hosting.orakel.production.domain;
          backend = "http://127.0.0.1:1";
        };
      };
    };
  };
  # The Orakel module is imported exactly where it is enabled: a host either carries both or neither.
  carriesModule = h: h.options.services ? orakel;
  importedOnlyWhereEnabled = h: carriesModule h == h.config.hosting.orakel.enable;
  importsWithoutEnabling = nixosConfigurations.iris.extendModules {
    modules = [ inputs.orakel.nixosModules.default ];
  };
in
# the committed host evaluates as it is, and gives no Turnstile key or allow-list in Nix: they
# are lines of the vault items' env field
assert committed.hosting.orakel.enable;
assert committed.hosting.orakel.valuesInEnvironmentFile;
assert passes committed;
assert ok committed.system.build.toplevel.drvPath;
assert lib.all (i: i.turnstileSiteKey == null && i.emailAllowlist == [ ]) [
  committed.hosting.orakel.production
  committed.hosting.orakel.staging
];
assert lib.all
  (
    u:
    !(
      committed.systemd.services.${u}.environment ? TURNSTILE_SITE_KEY
      || committed.systemd.services.${u}.environment ? EMAIL_ALLOWLIST
    )
  )
  [
    "orakel-backend"
    "orakel-staging-backend"
  ];
# twin: with the switch off the same host stops for exactly those four values and for nothing
# else, it does not build, and with stand-in values it passes and builds again
assert !(passes withoutSwitch);
assert ok (map (a: a.assertion) withoutSwitch.assertions);
assert lib.all (
  a: a.assertion || lib.hasInfix "only the owner can give" a.message
) withoutSwitch.assertions;
assert !(ok withoutSwitch.system.build.toplevel.drvPath);
assert passes withoutSwitchWithValues;
assert ok withoutSwitchWithValues.system.build.toplevel.drvPath;
assert withoutSwitchWithValues.systemd.services.orakel-backend.environment.TURNSTILE_SITE_KEY != "";
assert
  withoutSwitchWithValues.systemd.services.orakel-staging-backend.environment.EMAIL_ALLOWLIST != "";

# the backend refuses to start without an allow-list while closed: staging always, production
# until it is open (the host file leaves it closed). Twins: opening production lifts the guard
# of production only; with the switch off nothing is guarded.
assert !committed.hosting.orakel.production.open;
assert guardWhileClosed committed;
assert productionGuarded [ ];
assert stagingGuarded [ ];
assert guardWhileClosed (plus openProduction);
assert !(productionGuarded [ openProduction ]);
assert stagingGuarded [ openProduction ];
assert !(guardWhileClosed withoutSwitchWithValues);
assert
  !(productionGuarded [
    switchOff
    ownerValues
  ]);
assert
  !(stagingGuarded [
    switchOff
    ownerValues
  ]);

# Cloudflare is trusted by Traefik at both public entrypoints and by the application, and by the
# same set: a range dropped on one side only is what the checks below refuse
assert cloudflareTrusted themis;
assert
  !(cloudflareTrusted (plus {
    hosting.traefik.public.trustedForwarders = lib.mkForce (lib.tail cloudflare.all);
  }));
assert
  !(cloudflareTrusted (plus {
    hosting.orakel.trustedProxies = lib.mkForce [ "loopback" ];
  }));
assert
  !(passes (plus {
    hosting.orakel.trustedProxies = lib.mkForce [ "loopback" ];
  }));
assert
  !(cloudflareTrusted (plus {
    hosting.traefik.public.trustedForwarders = lib.mkForce [ ];
  }));
# the other public host does not trust anybody's forwarded headers
assert hestia.hosting.traefik.public.trustedForwarders == [ ];

# the backup: its own repository in its own folder, on the Storage Box hestia uses, with its
# own password item and its own Healthchecks check
assert cfg.enable && restic.enable;
assert cfg.repository != hestia.hosting.backup.repository;
assert lib.attrNames restic.repos == [ cfg.repository ];
assert themis.systemd.services ? "restic-${cfg.repository}";
assert restic.storageBox == hestia.backup.restic.storageBox;
assert
  repo.passwordReference
  != hestia.backup.restic.repos.${hestia.hosting.backup.repository}.passwordReference;
assert lib.hasInfix cfg.repository repo.passwordReference;
assert restic.healthchecksReference != hestia.backup.restic.healthchecksReference;
assert !restic.homelab.enable;
assert
  cfg.storageBox.user != nixosConfigurations.nixos-manager.config.backup.restic.storageBox.user;
# all of the Storage Box or no backup, so a half-written block cannot back up to nowhere
assert lib.all
  (
    field:
    !(passes (plus {
      hosting.backup.storageBox.${field} = lib.mkForce null;
    }))
  )
  [
    "user"
    "host"
    "hostKey"
  ];

# what restic reads is what the module made for it: the folder of its hourly snapshots and the
# uploads, never a live database and nothing of staging's. The snapshot job is on for production,
# so that folder fills; staging has none.
assert production.backup.enable && themis.systemd.timers ? orakel-backup;
assert !staging.backup.enable && !(themis.systemd.services ? orakel-staging-backup);
assert lib.length (lib.unique (productionStores themis)) == 2;
assert readsAllOfProduction themis;
assert !(readsAnyOfStaging themis);
assert !(readsLiveDatabase themis);
assert cfg.sqlite == { };
assert repo.local.paths == cfg.paths ++ cfg.extraPaths;
assert production.user != staging.user && production.dataDir != staging.dataDir;
# twins: nothing given, one folder only, the other only, the strings of the old design
assert
  !(readsAllOfProduction (plus {
    hosting.backup.extraPaths = lib.mkForce [ ];
  }));
assert
  !(readsAllOfProduction (plus {
    hosting.backup.extraPaths = lib.mkForce [ (uploadsRoot themis "orakel-backend") ];
  }));
assert
  !(readsAllOfProduction (plus {
    hosting.backup.extraPaths = lib.mkForce [ (snapshotFolder themis "orakel-backup") ];
  }));
assert
  !(readsAllOfProduction (plus {
    hosting.backup.extraPaths = lib.mkForce [
      "/var/lib/orakel/data/uploads"
      "/var/lib/orakel/data"
    ];
  }));
# twins: staging's data folder, its uploads, its snapshot folder once its snapshots are on
assert readsAnyOfStaging (plus {
  hosting.backup.extraPaths = [ staging.dataDir ];
});
assert readsAnyOfStaging (plus {
  hosting.backup.extraPaths = [ (uploadsRoot themis "orakel-staging-backend") ];
});
assert
  let
    withSnapshots = plus { services.orakel.instances.staging.backup.enable = true; };
  in
  readsAnyOfStaging (plus {
    services.orakel.instances.staging.backup.enable = true;
    hosting.backup.extraPaths = [ (snapshotFolder withSnapshots "orakel-staging-backup") ];
  });
# twins: the folder that holds the live database, the file, its journal, restic's own copy of it
assert readsLiveDatabase (plus {
  hosting.backup.extraPaths = [ production.dataDir ];
});
assert readsLiveDatabase (plus {
  hosting.backup.extraPaths = [ (liveDatabase themis "orakel-backend") ];
});
assert readsLiveDatabase (plus {
  hosting.backup.extraPaths = [ "${liveDatabase themis "orakel-backend"}-wal" ];
});
assert readsLiveDatabase (plus {
  hosting.backup.sqlite.orakel = liveDatabase themis "orakel-backend";
});
# the module's snapshots switched off leave nothing to read: the host refuses, instead of
# backing up the uploads alone
assert
  !(passes (plus {
    services.orakel.backup.enable = lib.mkForce false;
  }));
# a path the module moves moves the backup with it, and the strings of before no longer do
assert
  let
    moved = plus {
      systemd.services.orakel-backup.serviceConfig = {
        StateDirectory = lib.mkForce "orakel-moved";
        ExecStart = lib.mkForce "snapshot ${production.dataDir}/orakel.db /var/lib/orakel-moved 24 14";
      };
      systemd.services.orakel-backend.environment.UPLOADS_ROOT =
        lib.mkForce "${production.dataDir}/files";
    };
  in
  readsAllOfProduction moved
  && lib.elem "/var/lib/orakel-moved" (resticPaths moved)
  && lib.elem "${production.dataDir}/files" (resticPaths moved);
assert
  !(readsAllOfProduction (plus {
    systemd.services.orakel-backup.serviceConfig.ExecStart =
      lib.mkForce "snapshot ${production.dataDir}/orakel.db /var/lib/orakel-moved 24 14";
  }));

# the check its ping URL names is declared on the monitor, and a backup whose check is not
# declared is what this refuses
assert pingedChecksExist (lib.attrValues (lib.mapAttrs (_: c: c.config) nixosConfigurations));
assert lib.elem (checkOf cfg.healthchecksReference) checkSlugs;
assert checkOf hestia.hosting.backup.healthchecksReference != checkOf cfg.healthchecksReference;
assert
  !(pingedChecksExist [
    (plus {
      hosting.backup.healthchecksReference = lib.mkForce "op://Homelab/healthchecks-ghost-backup/url";
    })
  ]);

# the monitor probes every public path themis serves, and a path it does not probe is what
# the twin shows
assert themis.hosting.traefik.public.sites != { };
assert probesOf themis.hosting.traefik.public.sites != [ ];
assert probed publicTargets themis.hosting.traefik.public.sites;
assert
  !(probed publicTargets
    (plus {
      hosting.traefik.public.sites.unwatched = {
        host = "unwatched.example.org";
        backend = "http://127.0.0.1:1";
      };
    }).hosting.traefik.public.sites
  );
# scraped over the tailnet at an address of its own, by the same monitor as hestia
assert scraped ? themis;
assert scraped.themis.address == committed.homelab.monitoring.address;
assert distinct (addresses scraped);
assert !(distinct (addresses (scraped // { clone = scraped.themis; })));
assert committed.homelab.monitoring.serverAddress == hestia.homelab.monitoring.serverAddress;
assert committed.homelab.monitoring.serverAddress != committed.homelab.monitoring.address;
assert committed.homelab.monitoring.publicAddress != null;
assert committed.homelab.monitoring.publicAddress != hestia.homelab.monitoring.publicAddress;
assert committed.homelab.monitoring.publicAddress != committed.homelab.monitoring.address;

# no two hosts claim a public hostname or a Tailscale Service prefix, and the Orakel module is
# carried only where it is enabled
assert distinct (publicHosts everyConfig);
assert !(distinct (publicHosts (everyConfig ++ [ (extend [ claimsThemisHost ]) ])));
assert distinct (prefixes everyConfig);
assert
  !(distinct (
    prefixes (
      everyConfig
      ++ [
        (nixosConfigurations.hestia.extendModules {
          modules = [ { hosting.traefik.servicePrefix = lib.mkForce themis.hosting.traefik.servicePrefix; } ];
        }).config
      ]
    )
  ));
assert ok (tools.publicSitesFrom { inherit lib; } { inherit nixosConfigurations; });
assert lib.all importedOnlyWhereEnabled (lib.attrValues nixosConfigurations);
assert carriesModule host;
assert !(importedOnlyWhereEnabled importsWithoutEnabling);

pkgs.runCommand "themis-orakel" { } "touch $out"
