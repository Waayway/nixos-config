# Evaluation check of themis, the host that serves Orakel (hosts/servers/themis.nix), as one
# host among the others: what it must agree on with them, and what it must not share.
# The module's own wiring (sites, secrets, staging, the closed production) is tests/hosting-orakel.nix;
# this one is about the host file and the flake around it.
#
# themis as committed does not evaluate to a system until the owner's values are in (SMTP
# account, Turnstile keys, e-mail allow-lists): that is by design. Every check that needs the
# whole host runs on themis plus stand-in values, which live in this file and nowhere else.
#
# Relationships, each with a twin in which the same check must fail:
#
#   - the committed host stops for the owner's values and for nothing else, and with values it
#     builds;
#   - Cloudflare: Traefik trusts every one of its ranges at both public entrypoints, and the
#     production backend's TRUSTED_PROXIES lists the same set (read from the real unit);
#   - the backup: its own repository (a different folder, unit and password item than hestia's)
#     on the same Storage Box hestia uses, backing up exactly what production keeps in
#     /var/lib/orakel and nothing of staging's, as the user that owns the database; the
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

  # Stand-ins for what only the owner can give. Not in the host file, by design; forced, so the
  # check says the same whether the host file still has its markers or the real values.
  ownerValues = lib.mapAttrsRecursive (_: lib.mkForce) {
    hosting.orakel = {
      smtp = {
        host = "smtp.example.org";
        user = "noreply@example.org";
        fromEmail = "noreply@example.org";
      };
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
  themis = extend [ ownerValues ];
  plus =
    m:
    extend [
      ownerValues
      m
    ];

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
  covers =
    c: dir:
    lib.any (p: p == dir || lib.hasPrefix "${dir}/" p) (
      c.hosting.backup.extraPaths ++ c.hosting.backup.paths ++ lib.attrValues c.hosting.backup.sqlite
    );
  backsUpOnlyProduction =
    c:
    lib.all (db: db == "${c.services.orakel.dataDir}/orakel.db") (
      lib.attrValues c.hosting.backup.sqlite
    )
    && lib.elem "${c.services.orakel.dataDir}/uploads" c.hosting.backup.extraPaths
    && covers c c.services.orakel.dataDir
    && !(covers c c.services.orakel.instances.staging.dataDir)
    # the raw database file is never in the file list: a WAL database copied as a file can be torn
    && !(lib.any (db: lib.elem db c.hosting.backup.extraPaths) (
      lib.attrValues c.hosting.backup.sqlite
    ));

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
# the committed host stops for the owner's values and for nothing else, and with them it builds
assert committed.hosting.orakel.enable;
assert !(passes committed);
assert ok (map (a: a.assertion) committed.assertions);
assert lib.all (
  a: a.assertion || lib.hasInfix "only the owner can give" a.message
) committed.assertions;
assert passes themis;
assert ok themis.system.build.toplevel.drvPath;
assert !(ok committed.system.build.toplevel.drvPath);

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

# what it backs up is what production keeps, taken as the user that owns it, and none of staging's
assert backsUpOnlyProduction themis;
assert repo.local.sqlite == cfg.sqlite && repo.local.sqliteAsOwner;
assert repo.local.paths == cfg.paths ++ cfg.extraPaths;
assert themis.users.users.${production.user}.isSystemUser;
assert production.user != staging.user && production.dataDir != staging.dataDir;
assert
  !(backsUpOnlyProduction (plus {
    hosting.backup.extraPaths = [ staging.dataDir ];
  }));
assert
  !(backsUpOnlyProduction (plus {
    hosting.backup.sqlite.staging = "${staging.dataDir}/orakel.db";
  }));
assert
  !(backsUpOnlyProduction (plus {
    hosting.backup.extraPaths = lib.mkForce [ ];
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
