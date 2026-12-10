# Evaluation check of the Orakel hosting module (modules/server/hosting/orakel.nix).
#
# The module is run on iris (a plain server) extended with the three things a host has to
# bring: the Orakel NixOS module, Traefik's public ingress behind Cloudflare, and the values
# only the owner can give. Those values are stand-ins that live in this file and nowhere else
# (the SMTP account of the example domain, and the Turnstile key Cloudflare publishes for
# tests); the host file carries none.
#
# The assertions are relationships, each with a twin: a configuration in which the very same
# check has to fail, so none of them can pass by being too weak to see anything.
#
#   - every public site of the module belongs to an enabled instance, on that instance's
#     hostname, with the frontend on the instance's frontend port and `/api` on its backend
#     port; and every enabled instance has such a site;
#   - the secrets an instance reads are opnix files outside the store, from one vault item per
#     instance, never the other instance's, root-only, and the units that read them are the
#     ones opnix restarts when they change;
#   - an instance that may use a Mollie test key sits behind basic auth, and nothing but the
#     backend's paths is exempt from it (so the frontend is never reachable without a
#     password), including whatever the monitor probes;
#   - the scheduler runs exactly when the allow-list is gone: a closed production, and staging
#     always, mail only an allow-list and run no scheduler; opening production changes
#     production only;
#   - the application trusts the same proxies as Traefik, so the visitor's address survives
#     Cloudflare and nothing believes a header Traefik would have replaced;
#   - each value the owner has to give is required on its own, and a host that has not imported
#     the Orakel module gets an assertion instead of a missing-option error;
#   - with `valuesInEnvironmentFile` the Turnstile site keys and the allow-lists are no longer
#     demanded in Nix and are passed on only when set (an empty one is not set, so the
#     environment file is the only source), and the backend then refuses to start without an
#     allow-list exactly while it is closed: staging always, production until it is open; with the
#     switch off the old demands stand and the backend gets no such guard;
#   - the staging instance is built from the staging input, production from the production one,
#     and no host that leaves the module off ever reads either input.
#
# The asserts run at evaluation: `nix eval .#checks.x86_64-linux.hosting-orakel.drvPath`.
{
  pkgs,
  lib,
  tools,
  inputs,
  nixosConfigurations,
}:
let
  host = nixosConfigurations.iris;
  cloudflare = tools.cloudflareRanges { };
  system = "x86_64-linux";

  ok = v: (builtins.tryEval (builtins.deepSeq v v)).success;
  sorted = lib.sort (a: b: a < b);
  passes = c: lib.all (a: a.assertion) c.assertions;
  extend = modules: (host.extendModules { inherit modules; }).config;

  # What a host brings: the module, the public ingress, Cloudflare's ranges in front of it.
  wiring = {
    imports = [ inputs.orakel.nixosModules.default ];
    hosting.traefik = {
      enable = true;
      public = {
        enable = true;
        acme.email = "owner@example.org";
        trustedForwarders = cloudflare.all;
      };
    };
  };
  # Stand-ins for what only the owner can give: the mail account, which stays a Nix value, and
  # the Turnstile site keys and allow-lists, which the vault's env field may hold instead.
  smtpValues = {
    hosting.orakel.smtp = {
      host = "smtp.example.org";
      port = 587;
      user = "noreply@example.org";
      fromName = "Example";
      fromEmail = "noreply@example.org";
    };
  };
  siteValues = {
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
  ownerValues = lib.recursiveUpdate smtpValues siteValues;
  enabled = {
    hosting.orakel.enable = true;
  };

  on = extend [
    wiring
    ownerValues
    enabled
  ];
  off = extend [
    wiring
    ownerValues
  ];
  plus =
    m:
    extend [
      wiring
      ownerValues
      enabled
      m
    ];
  # The values in the environment file: the mail account in Nix, nothing else, the switch on.
  switched = {
    hosting.orakel.valuesInEnvironmentFile = true;
  };
  inEnv =
    m:
    extend [
      wiring
      smtpValues
      enabled
      switched
      m
    ];
  # The same host with the switch off (its default) and no Turnstile keys or allow-lists in Nix.
  notInEnv = extend [
    wiring
    smtpValues
    enabled
  ];

  # ---- the relations -----------------------------------------------------------------------
  instances =
    c:
    lib.optional c.services.orakel.enable {
      name = null;
      prefix = "orakel";
      cfg = c.services.orakel;
    }
    ++ lib.mapAttrsToList (n: i: {
      name = n;
      prefix = "orakel-${n}";
      cfg = i;
    }) (lib.filterAttrs (_: i: i.enable) c.services.orakel.instances);
  sites = c: c.hosting.traefik.public.sites;
  orakelSites = c: lib.filterAttrs (n: _: lib.hasPrefix "orakel" n) (sites c);
  hostOf = a: lib.removePrefix "https://" a;
  loopback = port: "http://127.0.0.1:${toString port}";

  siteOf = c: i: lib.filterAttrs (_: s: s.host == hostOf i.cfg.publicAddress) (sites c);
  wired =
    c: i:
    let
      found = lib.attrValues (siteOf c i);
      s = lib.head found;
    in
    lib.length found == 1
    && s.backend == loopback i.cfg.frontend.port
    && s.pathPrefixes ? "/api"
    && lib.all (b: b == loopback i.cfg.backendPort) (lib.attrValues s.pathPrefixes);
  allWired =
    c:
    lib.all (wired c) (instances c)
    && lib.all (s: lib.any (i: hostOf i.cfg.publicAddress == s.host) (instances c)) (
      lib.attrValues (orakelSites c)
    );

  secretNames = c: lib.attrNames c.services.onepassword-secrets.secretPaths;
  pathOf = c: n: c.services.onepassword-secrets.secretPaths.${n};
  nameOfPath = c: p: lib.findFirst (n: pathOf c n == p) null (secretNames c);
  secretOf = c: p: c.services.onepassword-secrets.secrets.${nameOfPath c p};
  itemOf = ref: lib.elemAt (lib.splitString "/" (lib.removePrefix "op://" ref)) 1;
  filesOf =
    i:
    lib.filter (f: f != null) [
      i.cfg.environmentFile
      i.cfg.mollie.apiKeyFile
      i.cfg.revalidate.secretFile
    ];
  # The unit that reads a file is restarted when it changes; the revalidate secret is read by
  # both units of an instance, the other two by the backend alone.
  readers =
    i: p:
    [ "${i.prefix}-backend" ] ++ lib.optional (p == i.cfg.revalidate.secretFile) "${i.prefix}-frontend";
  secretsOk =
    c:
    let
      is = instances c;
      items = i: lib.unique (map (p: itemOf (secretOf c p).reference) (filesOf i));
      files = lib.concatMap filesOf is;
    in
    lib.all (
      i:
      lib.all (
        p:
        nameOfPath c p != null
        && !(lib.hasPrefix builtins.storeDir p)
        && lib.hasPrefix "op://Homelab/" (secretOf c p).reference
        && (secretOf c p).owner == "root"
        && (secretOf c p).mode == "0400"
        && sorted (secretOf c p).services == sorted (readers i p)
        && lib.all (u: c.systemd.services ? ${u}) (secretOf c p).services
      ) (filesOf i)
      # one vault item per instance
      && lib.length (items i) == 1
    ) is
    # and no two instances share a file or an item
    && lib.length (lib.unique files) == lib.length files
    && lib.length (lib.unique (lib.concatMap items is)) == lib.length is;

  # An instance with a test payment key is behind basic auth, and what is exempt from it is
  # only what the backend serves, the monitor's probe included.
  stagingSafe =
    c:
    lib.all (
      i:
      let
        s = lib.head (lib.attrValues (siteOf c i));
        underBackend = p: lib.any (pre: lib.hasPrefix pre p) (lib.attrNames s.pathPrefixes);
      in
      !i.cfg.allowTestPaymentKey
      || (
        s.basicAuth.usersReference != null
        && lib.all underBackend s.basicAuth.exemptPaths
        && lib.all (p: lib.elem p s.basicAuth.exemptPaths) s.probePaths
      )
    ) (instances c);
  # Every site behind basic auth leaves its probe paths open: a probe cannot send a password.
  probesReach =
    c:
    lib.all (
      s:
      s.basicAuth.usersReference == null || lib.all (p: lib.elem p s.basicAuth.exemptPaths) s.probePaths
    ) (lib.attrValues (sites c));
  # The scheduler runs exactly when nothing limits the mail to a list.
  closedOrOpen =
    c: lib.all (i: i.cfg.schedulerEnabled == (i.cfg.emailAllowlist == [ ])) (instances c);
  # The backend refuses to start without an allow-list exactly while it is closed.
  guardWhileClosed =
    c: lib.all (i: i.cfg.emailAllowlistRequired == !i.cfg.schedulerEnabled) (instances c);
  # What the units are told: a variable is there when Nix set it, and absent when it did not.
  unitEnv = c: i: c.systemd.services."${i.prefix}-backend".environment;
  setsNone =
    c:
    lib.all (i: !((unitEnv c i) ? EMAIL_ALLOWLIST || (unitEnv c i) ? TURNSTILE_SITE_KEY)) (instances c);
  # The guard is in the backend's start script, so a guarded unit starts another script.
  startOf = c: unit: c.systemd.services.${unit}.serviceConfig.ExecStart;
  stagingClosed =
    c:
    let
      st = c.services.orakel.instances.staging;
    in
    !st.schedulerEnabled && st.emailAllowlist != [ ] && st.appEnv == "production";

  trustsAsTraefik =
    c:
    lib.all (
      i:
      sorted (lib.unique i.cfg.trustedProxies)
      == sorted (lib.unique ([ "loopback" ] ++ c.hosting.traefik.public.trustedForwarders))
    ) (instances c);

  # ---- the twins ---------------------------------------------------------------------------
  stagingPortMoved = plus { services.orakel.instances.staging.backendPort = lib.mkForce 9090; };
  productionGone = plus { services.orakel.enable = lib.mkForce false; };
  stagingSharesProductionEnv = plus (
    { config, ... }:
    {
      services.orakel.instances.staging.environmentFile =
        lib.mkForce config.services.orakel.environmentFile;
    }
  );
  stagingEnvInStore = plus {
    services.orakel.instances.staging.environmentFile = lib.mkForce "/nix/store/0000-staging.env";
  };
  stagingEnvNotRestarting = plus {
    services.onepassword-secrets.secrets.orakelStagingEnv.services = lib.mkForce [ "orakel-backend" ];
  };
  stagingOpen = plus {
    hosting.traefik.public.sites.orakel-staging.basicAuth.usersReference = lib.mkForce null;
    hosting.traefik.public.sites.orakel-staging.basicAuth.exemptPaths = lib.mkForce [ ];
  };
  stagingFrontendExempt = plus {
    hosting.traefik.public.sites.orakel-staging.basicAuth.exemptPaths = lib.mkForce [ "/" ];
  };
  stagingProbeBehindAuth = plus {
    hosting.traefik.public.sites.orakel-staging.probePaths = lib.mkForce [ "/" ];
  };
  schedulerWhileClosed = plus { services.orakel.schedulerEnabled = lib.mkForce true; };
  opened = plus { hosting.orakel.production.open = true; };
  unlistedProxies = plus { hosting.orakel.trustedProxies = lib.mkForce [ "loopback" ]; };
  traefikTrustsNobody = plus { hosting.traefik.public.trustedForwarders = lib.mkForce [ ]; };
  sameDomain = plus { hosting.orakel.staging.domain = "hetorakeltheater.nl"; };
  openInEnv = inEnv { hosting.orakel.production.open = true; };
  guardDroppedWhileClosed = inEnv { services.orakel.emailAllowlistRequired = lib.mkForce false; };
  guardOnWhileOpen = inEnv {
    hosting.orakel.production.open = true;
    services.orakel.emailAllowlistRequired = lib.mkForce true;
  };

  withoutValue = path: plus (lib.setAttrByPath path (lib.mkForce null));
  ownerOptions = [
    [
      "hosting"
      "orakel"
      "smtp"
      "host"
    ]
    [
      "hosting"
      "orakel"
      "smtp"
      "user"
    ]
    [
      "hosting"
      "orakel"
      "smtp"
      "fromEmail"
    ]
    [
      "hosting"
      "orakel"
      "production"
      "turnstileSiteKey"
    ]
    [
      "hosting"
      "orakel"
      "staging"
      "turnstileSiteKey"
    ]
  ];

  # ---- packages ----------------------------------------------------------------------------
  # Stand-ins for the staging input with packages of their own, to see which instance reads
  # which input. The frontend takes its address at build time and carries it in its name.
  stagingOrakel = pkgs.runCommand "stand-in-staging-orakel" { } "touch $out";
  stagingFrontend =
    lib.makeOverridable
      (
        { siteUrl, imageHost }:
        pkgs.runCommand "stand-in-staging-frontend-${hostOf siteUrl}" { } "touch $out"
      )
      {
        siteUrl = "https://unset.invalid";
        imageHost = "https://unset.invalid";
      };
  withStagingInput =
    (host.extendModules {
      modules = [
        wiring
        ownerValues
        enabled
      ];
      specialArgs.inputs = inputs // {
        orakel-staging.packages.${system} = {
          orakel = stagingOrakel;
          orakel-frontend = stagingFrontend;
        };
      };
    }).config;

  # An `inputs` that explodes when either Orakel input is read.
  poisoned = inputs // {
    orakel = throw "the production input was read";
    orakel-staging = throw "the staging input was read";
  };
  readsInputs =
    modules:
    !(ok
      (host.extendModules {
        inherit modules;
        specialArgs.inputs = poisoned;
      }).config.system.build.toplevel.drvPath
    );

  staging = on.services.orakel.instances.staging;
  vaultItems = lib.filter (n: lib.hasPrefix "orakel" n || n == "hostingTraefikAuthOrakelStaging") (
    secretNames on
  );
in
# a host that leaves the module off gets nothing from it, and never reads the private inputs
assert !off.hosting.orakel.enable;
assert orakelSites off == { };
assert !(lib.any (n: lib.hasPrefix "orakel" n) (secretNames off));
assert !off.services.orakel.enable;
assert !(readsInputs [ ]);
# enabling it on a host that did not import the Orakel module is an assertion, not a missing
# option
assert
  let
    bare =
      (host.extendModules {
        modules = [
          ownerValues
          enabled
        ];
      }).config;
  in
  ok (map (a: a.assertion) bare.assertions) && !(passes bare);
# and a host that does enable it reads them (the poison would fire)
assert readsInputs [
  wiring
  ownerValues
  enabled
];

# the configuration as a whole holds together, and the Orakel module accepts what it is given
assert passes on;
assert ok on.system.build.toplevel.drvPath;
assert orakelSites on != { };
assert lib.length (instances on) == 2;

# every site belongs to an enabled instance and every instance has its site: the twins move a
# port, and remove an instance
assert allWired on;
assert !(allWired stagingPortMoved);
assert !(allWired productionGone);
# the site names are the ones the monitor and the routes are collected under
assert
  lib.attrNames (orakelSites on) == [
    "orakel"
    "orakel-staging"
  ];

# the secrets: from the vault, outside the store, one item per instance, restarted by the
# right units; the htpasswd of the staging site is Traefik's, from the staging item
assert secretsOk on;
assert !(secretsOk stagingSharesProductionEnv);
assert !(secretsOk stagingEnvInStore);
assert !(secretsOk stagingEnvNotRestarting);
assert on.services.onepassword-secrets.secrets.hostingTraefikAuthOrakelStaging.owner == "traefik";
assert
  itemOf on.services.onepassword-secrets.secrets.hostingTraefikAuthOrakelStaging.reference
  == itemOf (secretOf on staging.environmentFile).reference;
assert lib.all (
  n: lib.hasPrefix "op://Homelab/" on.services.onepassword-secrets.secrets.${n}.reference
) vaultItems;
assert !(lib.any (n: lib.hasPrefix builtins.storeDir (pathOf on n)) vaultItems);

# staging is behind basic auth, and nothing but the backend is exempt from it
assert stagingSafe on;
assert staging.allowTestPaymentKey;
assert !on.services.orakel.allowTestPaymentKey;
assert !(stagingSafe stagingOpen);
assert !(stagingSafe stagingFrontendExempt);
assert !(stagingSafe stagingProbeBehindAuth);
assert probesReach on;
assert !(probesReach stagingProbeBehindAuth);
# what the monitor probes is on the sites, and the collection of them finds both
assert lib.all (s: s.probePaths != [ ]) (lib.attrValues (orakelSites on));
assert
  lib.attrNames (
    lib.filterAttrs (_: s: s.declaredBy == "orakel-host") (
      tools.publicSitesFrom { inherit lib; } {
        nixosConfigurations.orakel-host.config = on;
      }
    )
  ) == lib.attrNames (sites on);

# closed and open: the scheduler runs exactly when nothing limits the mail to a list; staging
# is closed whatever production does
assert closedOrOpen on;
assert stagingClosed on;
assert !on.services.orakel.schedulerEnabled && on.services.orakel.emailAllowlist != [ ];
assert closedOrOpen opened;
assert stagingClosed opened;
assert opened.services.orakel.schedulerEnabled && opened.services.orakel.emailAllowlist == [ ];
assert !(closedOrOpen schedulerWhileClosed);

# the application trusts what Traefik trusts, and Cloudflare's ranges are in both
assert trustsAsTraefik on;
assert lib.all (i: lib.all (r: lib.elem r i.cfg.trustedProxies) cloudflare.all) (instances on);
assert lib.elem "loopback" on.services.orakel.trustedProxies;
assert trustsAsTraefik (plus {
  hosting.traefik.public.trustedForwarders = lib.mkForce [ "203.0.113.0/24" ];
});
assert !(trustsAsTraefik unlistedProxies);
assert !(passes unlistedProxies);
assert trustsAsTraefik traefikTrustsNobody;
assert passes traefikTrustsNobody;

# each of the owner's values is required on its own, and with them all it holds
assert lib.all (path: !(passes (withoutValue path))) ownerOptions;
assert !(ok (withoutValue (lib.head ownerOptions)).system.build.toplevel.drvPath);
assert lib.all (path: ok (map (a: a.assertion) (withoutValue path).assertions)) ownerOptions;
assert
  !(passes (plus {
    hosting.orakel.staging.emailAllowlist = lib.mkForce [ ];
  }));
assert
  !(passes (plus {
    hosting.orakel.production.emailAllowlist = lib.mkForce [ ];
  }));
# an open production needs no allow-list
assert passes (plus {
  hosting.orakel.production.open = true;
  hosting.orakel.production.emailAllowlist = lib.mkForce [ ];
});
assert !(passes sameDomain);

# the values in the environment file: none of the four is demanded in Nix, the mail account
# still is, and with the switch off (the default) the four are demanded as before
assert !on.hosting.orakel.valuesInEnvironmentFile;
assert (inEnv { }).hosting.orakel.valuesInEnvironmentFile;
assert passes (inEnv { });
assert ok (inEnv { }).system.build.toplevel.drvPath;
assert !(passes notInEnv);
assert !(ok notInEnv.system.build.toplevel.drvPath);
assert lib.all (path: !(passes (inEnv (lib.setAttrByPath path (lib.mkForce null))))) [
  [
    "hosting"
    "orakel"
    "smtp"
    "host"
  ]
  [
    "hosting"
    "orakel"
    "smtp"
    "user"
  ]
  [
    "hosting"
    "orakel"
    "smtp"
    "fromEmail"
  ]
];
# without them in Nix nothing is set for either instance, neither the options handed to the
# module nor the variables of the units, so the environment file is the only source; with them
# in Nix both are set (the twins)
assert
  let
    c = inEnv { };
    st = c.services.orakel.instances.staging;
  in
  c.services.orakel.turnstileSiteKey == null
  && st.turnstileSiteKey == null
  && c.services.orakel.emailAllowlist == [ ]
  && st.emailAllowlist == [ ];
assert setsNone (inEnv { });
assert !(setsNone on);
assert !(setsNone (inEnv siteValues));
# an empty string is not set either; a value that is set reaches the module, and the environment
# file winning over it is why both together are allowed
assert
  let
    c = inEnv {
      hosting.orakel.production.turnstileSiteKey = "";
      hosting.orakel.staging.turnstileSiteKey = "";
    };
  in
  c.services.orakel.turnstileSiteKey == null
  && c.services.orakel.instances.staging.turnstileSiteKey == null
  && setsNone c;
assert
  let
    c = inEnv siteValues;
  in
  passes c
  && c.services.orakel.turnstileSiteKey == "1x00000000000000000000AA"
  && c.services.orakel.emailAllowlist == [ "tester@example.org" ]
  && c.services.orakel.instances.staging.emailAllowlist == [ "tester@example.org" ];
# the guard: staging always and production until it is open; none without the switch
assert guardWhileClosed (inEnv { });
assert (inEnv { }).services.orakel.emailAllowlistRequired;
assert (inEnv { }).services.orakel.instances.staging.emailAllowlistRequired;
assert passes openInEnv;
assert guardWhileClosed openInEnv;
assert !openInEnv.services.orakel.emailAllowlistRequired;
assert openInEnv.services.orakel.instances.staging.emailAllowlistRequired;
assert !(guardWhileClosed on);
assert !(guardWhileClosed notInEnv);
assert !on.services.orakel.emailAllowlistRequired;
assert !on.services.orakel.instances.staging.emailAllowlistRequired;
assert !(guardWhileClosed guardDroppedWhileClosed);
assert !(guardWhileClosed guardOnWhileOpen);
# the guard reaches the backend's start script, and only where it is required
assert startOf (inEnv { }) "orakel-backend" != startOf on "orakel-backend";
assert startOf (inEnv { }) "orakel-staging-backend" != startOf on "orakel-staging-backend";
assert startOf openInEnv "orakel-backend" == startOf on "orakel-backend";
assert startOf openInEnv "orakel-staging-backend" != startOf on "orakel-staging-backend";
# opening production leaves staging closed, and drops the allow-list Nix would have given
assert openInEnv.services.orakel.schedulerEnabled;
assert !openInEnv.services.orakel.instances.staging.schedulerEnabled;
assert
  (inEnv (lib.recursiveUpdate siteValues { hosting.orakel.production.open = true; }))
  .services.orakel.emailAllowlist == [ ];

# a different production name moves everything that carries it, and staging's follows it
assert
  let
    c = plus { hosting.orakel.production.domain = "example.org"; };
  in
  allWired c
  && c.hosting.orakel.staging.domain == "staging.example.org"
  && c.services.orakel.publicAddress == "https://example.org"
  && c.services.orakel.frontend.siteUrl == "https://example.org";

# the staging instance is built from the staging input and production from the production one,
# the staging frontend for the staging address
assert withStagingInput.services.orakel.instances.staging.package == stagingOrakel;
assert withStagingInput.services.orakel.package != stagingOrakel;
assert withStagingInput.services.orakel.package == inputs.orakel.packages.${system}.orakel;
assert lib.hasSuffix "-${on.hosting.orakel.staging.domain}"
  withStagingInput.services.orakel.instances.staging.frontend.package.name;
assert
  !(lib.hasInfix "unset.invalid" withStagingInput.services.orakel.instances.staging.frontend.package.name);

# the runbook's tools are on the path only where the module is on
assert lib.any (p: lib.getName p == "sqlite") on.environment.systemPackages;
assert !(lib.any (p: lib.getName p == "sqlite") off.environment.systemPackages);

pkgs.runCommand "hosting-orakel" { } "touch $out"
