# Orakel Theater on themis (docs/themis.md): production as the default instance of
# `services.orakel` (units orakel-backend and orakel-frontend, /var/lib/orakel, `orakel-ctl`)
# and staging as `services.orakel.instances.staging` (orakel-staging-*, /var/lib/orakel-staging,
# `orakel-ctl-staging`), each behind its own public site of `hosting.traefik`.
#
# `services.orakel` comes from the Orakel flake's NixOS module, which only the host that runs
# Orakel imports (hosts/servers/themis.nix, `inputs.orakel.nixosModules.default`): the input is
# a private repository, and importing it everywhere would make every host fetch it. This
# module therefore only sets `services.orakel` when that option exists, and refuses to be
# enabled where it does not.
#
# The options, beyond `enable`:
#   - `production.domain`, `staging.domain`: the two public names (Cloudflare proxies both);
#   - `production.open`: false (the default) keeps the scheduler off and mail limited to an
#     allow-list; flipping it to true is the one edit that opens the site;
#   - `smtp.*`, `<instance>.turnstileSiteKey`, `<instance>.emailAllowlist`: values only the
#     owner can give, no defaults; evaluation stops until they are set;
#   - `valuesInEnvironmentFile`: the owner keeps the Turnstile site keys and the allow-lists as
#     lines of the `env` field of the vault items instead. Nix cannot read them, so evaluation no
#     longer asks for them, they are passed on only when set, and the backend refuses to start
#     without an allow-list (`emailAllowlistRequired`) for staging always and for production
#     while it is not open;
#   - `trustedProxies`: what both instances believe as forwarding proxies, by default
#     loopback plus whatever `hosting.traefik.public.trustedForwarders` trusts (one list).
#
# Secrets live in the 1Password vault Homelab and are fetched by opnix, root-owned 0400, never
# in the store (the names are the contract with the vault, `vault` below). The htpasswd of the
# staging site is read by Traefik, which declares that secret itself.
{
  config,
  lib,
  options,
  pkgs,
  inputs,
  hostPlatform,
  ...
}:
let
  # The contract with the vault: item and field names, in one place. A rename in 1Password is
  # one edit here.
  vault = {
    production = {
      item = "orakel-production";
      # KEY=VALUE lines: SECRET_KEY, SMTP_PASSWORD, TURNSTILE_SECRET and, with
      # `valuesInEnvironmentFile`, TURNSTILE_SITE_KEY and EMAIL_ALLOWLIST
      env = "env";
      mollieApiKey = "mollie-api-key";
      revalidateSecret = "revalidate-secret";
    };
    staging = {
      item = "orakel-staging";
      env = "env";
      mollieApiKey = "mollie-api-key";
      revalidateSecret = "revalidate-secret";
      htpasswd = "htpasswd"; # basic auth of the staging site, read by Traefik
    };
  };
  reference = item: field: "op://Homelab/${item}/${field}";

  # Loopback ports of the two instances: the Traefik routes and the units are written from
  # these, so they cannot drift apart.
  ports = {
    production = {
      backend = 8080;
      frontend = 3000;
    };
    staging = {
      backend = 8081;
      frontend = 3001;
    };
  };
  url = port: "http://127.0.0.1:${toString port}";

  cfg = config.hosting.orakel;
  pub = config.hosting.traefik.public;
  secretPaths = config.services.onepassword-secrets.secretPaths;
  system = pkgs.stdenv.hostPlatform.system;
  haveModule = options ? services && options.services ? orakel;

  secret = ref: units: {
    reference = ref;
    services = units;
    owner = "root";
    mode = "0400";
  };

  # What each instance reads, and which units to restart when it changes (bare unit names:
  # opnix orders and restarts `systemd.services.<name>`).
  secrets = {
    orakelProductionEnv = secret (reference vault.production.item vault.production.env) [
      "orakel-backend"
    ];
    orakelProductionMollie = secret (reference vault.production.item vault.production.mollieApiKey) [
      "orakel-backend"
    ];
    orakelProductionRevalidate =
      secret (reference vault.production.item vault.production.revalidateSecret)
        [
          "orakel-backend"
          "orakel-frontend"
        ];
    orakelStagingEnv = secret (reference vault.staging.item vault.staging.env) [
      "orakel-staging-backend"
    ];
    orakelStagingMollie = secret (reference vault.staging.item vault.staging.mollieApiKey) [
      "orakel-staging-backend"
    ];
    orakelStagingRevalidate = secret (reference vault.staging.item vault.staging.revalidateSecret) [
      "orakel-staging-backend"
      "orakel-staging-frontend"
    ];
  };

  # The staging instance is built from its own input (the branch it follows), the module and
  # production from the production input. The frontend takes its public address at build
  # time, as the module's own default does.
  stagingPackages = inputs.orakel-staging.packages.${system};
  stagingFrontend =
    let
      siteUrl = config.services.orakel.instances.staging.frontend.siteUrl;
    in
    if siteUrl == null then
      stagingPackages.orakel-frontend
    else
      stagingPackages.orakel-frontend.override {
        inherit siteUrl;
        imageHost = siteUrl;
      };

  inEnv = cfg.valuesInEnvironmentFile;

  # The owner's values that the application refuses to start production without. The Turnstile
  # site keys are among them unless they are lines of the environment file.
  missing =
    lib.optional (cfg.smtp.host == null) "hosting.orakel.smtp.host"
    ++ lib.optional (cfg.smtp.user == null) "hosting.orakel.smtp.user"
    ++ lib.optional (cfg.smtp.fromEmail == null) "hosting.orakel.smtp.fromEmail"
    ++ lib.optionals (!inEnv) (
      lib.optional (cfg.production.turnstileSiteKey == null) "hosting.orakel.production.turnstileSiteKey"
      ++ lib.optional (cfg.staging.turnstileSiteKey == null) "hosting.orakel.staging.turnstileSiteKey"
    );

  # What goes to the module. With the values in the environment file, an empty string is not
  # set either (the module sets a variable only for a non-null key, and the file wins over it
  # anyway); without, the value goes as it is.
  siteKey = v: if inEnv && v == "" then null else v;
in
lib.optionalAttrs hostPlatform.isLinux {
  options.hosting.orakel = {
    enable = lib.mkEnableOption "Orakel Theater, production and staging, behind this host's public Traefik";

    valuesInEnvironmentFile = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        The Turnstile site keys and the e-mail allow-lists are lines of the `env` field of the
        vault items (`TURNSTILE_SITE_KEY`, `EMAIL_ALLOWLIST`), not Nix values; Nix cannot read
        that file. true: evaluation no longer demands `<instance>.turnstileSiteKey` and
        `<instance>.emailAllowlist` (the mail account stays a Nix value and is still demanded);
        they are handed to the Orakel module only when set (null, an empty string or an empty
        list is not set, and then the file is the only source); and the backend refuses to start
        when `EMAIL_ALLOWLIST` is empty once the file is loaded (`emailAllowlistRequired`), for
        staging always and for production while `production.open` is false. A site that is not
        open therefore never mails real visitors, whatever the file holds. A value set in Nix
        as well is allowed; the line in the file wins over it. An open production needs no
        allow-list and is not guarded, but a line `EMAIL_ALLOWLIST=` with addresses in the
        file still limits its mail: remove or empty that line when opening the site.
        false (the default): the four values are demanded in Nix, and the backend gets no guard.
      '';
    };

    production = {
      domain = lib.mkOption {
        type = lib.types.str;
        default = "hetorakeltheater.nl";
        description = "Production's public hostname.";
      };
      open = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether the owner has opened the site. false: the scheduler is off and the site mails
          only an allow-list (`emailAllowlist`, or the `EMAIL_ALLOWLIST` line of the env file with
          `valuesInEnvironmentFile`, where the backend then refuses to start without one). true:
          the scheduler runs and the allow-list of Nix is dropped. The one edit that makes
          production behave like production.
        '';
      };
      emailAllowlist = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = ''
          Addresses production may mail while it is not `open`. Needed (non-empty) until then,
          unless `valuesInEnvironmentFile`: then it may stay empty and the `EMAIL_ALLOWLIST` line
          of the env file is the list (and wins when both exist).
        '';
      };
      turnstileSiteKey = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          TURNSTILE_SITE_KEY for the production hostname. The owner's value; no default. With
          `valuesInEnvironmentFile` it may stay null: the line in the env file is then the only
          source (and wins when both exist).
        '';
      };
    };

    staging = {
      domain = lib.mkOption {
        type = lib.types.str;
        default = "staging.${cfg.production.domain}";
        defaultText = lib.literalExpression ''"staging.''${config.hosting.orakel.production.domain}"'';
        description = "Staging's public hostname, behind basic auth.";
      };
      emailAllowlist = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = ''
          Addresses staging may mail. Always needed (non-empty): staging must never mail real
          visitors. With `valuesInEnvironmentFile` it may stay empty and the `EMAIL_ALLOWLIST`
          line of the env file is the list (and wins when both exist); the backend refuses to
          start without one.
        '';
      };
      turnstileSiteKey = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          TURNSTILE_SITE_KEY for the staging hostname. The owner's value; no default. With
          `valuesInEnvironmentFile` it may stay null: the line in the env file is then the only
          source (and wins when both exist).
        '';
      };
    };

    smtp = {
      host = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "SMTP_HOST of the mail account both instances send through. The owner's value; no default.";
      };
      port = lib.mkOption {
        type = lib.types.nullOr lib.types.port;
        default = null;
        description = "SMTP_PORT. null: the application's own default.";
      };
      user = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "SMTP_USER (the password is SMTP_PASSWORD in the vault's env field). The owner's value; no default.";
      };
      fromName = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "SMTP_FROM_NAME.";
      };
      fromEmail = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "SMTP_FROM_EMAIL. The owner's value; no default.";
      };
    };

    trustedProxies = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "loopback" ] ++ pub.trustedForwarders;
      defaultText = lib.literalExpression ''[ "loopback" ] ++ config.hosting.traefik.public.trustedForwarders'';
      description = ''
        TRUSTED_PROXIES of both instances: the peers whose forwarding header the application
        believes. Traefik is on loopback; the ranges are the proxies in front of Traefik
        (Cloudflare), which Traefik itself has to trust to keep the visitor's address.
        Keep it equal to loopback plus `hosting.traefik.public.trustedForwarders`; an
        assertion refuses anything else.
      '';
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        assertions = [
          {
            assertion = haveModule;
            message = "hosting.orakel needs the Orakel NixOS module: imports = [ inputs.orakel.nixosModules.default ] in the host file.";
          }
          {
            assertion = config.hosting.traefik.enable && pub.enable;
            message = "hosting.orakel needs hosting.traefik with the public ingress (its two public sites).";
          }
          {
            assertion = missing == [ ];
            message = ''
              hosting.orakel: values only the owner can give are not set, and the application
              refuses to start production without them: ${lib.concatStringsSep ", " missing}.
            '';
          }
          {
            assertion = inEnv || cfg.staging.emailAllowlist != [ ];
            message = "hosting.orakel.staging.emailAllowlist must not be empty: staging must never mail real visitors (a list only the owner can give; or set hosting.orakel.valuesInEnvironmentFile and put EMAIL_ALLOWLIST in the env field of the vault item).";
          }
          {
            assertion = inEnv || cfg.production.open || cfg.production.emailAllowlist != [ ];
            message = "hosting.orakel.production.emailAllowlist must not be empty while production is not open: until then it may mail only that list (a list only the owner can give; or set hosting.orakel.valuesInEnvironmentFile and put EMAIL_ALLOWLIST in the env field of the vault item).";
          }
          {
            assertion = cfg.production.domain != cfg.staging.domain;
            message = "hosting.orakel: production and staging need different domains (both are Host(...) routers).";
          }
          {
            # The application must believe exactly what Traefik believes: fewer and every visitor
            # is one of Cloudflare's addresses (one rate-limit bucket), more and the application
            # trusts a header Traefik would have replaced.
            assertion =
              lib.sort (a: b: a < b) (lib.unique cfg.trustedProxies)
              == lib.sort (a: b: a < b) (lib.unique ([ "loopback" ] ++ pub.trustedForwarders));
            message = "hosting.orakel.trustedProxies must be loopback plus hosting.traefik.public.trustedForwarders: the application and Traefik have to trust the same proxies.";
          }
        ];

        # sqlite3 for the runbook: `.backup`, integrity checks, looking inside a restored copy.
        environment.systemPackages = [ pkgs.sqlite ];

        services.onepassword-secrets.secrets = secrets;

        hosting.traefik.public.sites = {
          orakel = {
            host = cfg.production.domain;
            backend = url ports.production.frontend;
            # Straight to the backend, not through the frontend's rewrite.
            pathPrefixes."/api" = url ports.production.backend;
            probePaths = [ "/api/health" ];
          };
          orakel-staging = {
            host = cfg.staging.domain;
            backend = url ports.staging.frontend;
            pathPrefixes."/api" = url ports.staging.backend;
            basicAuth = {
              usersReference = reference vault.staging.item vault.staging.htpasswd;
              # The monitor's probe and Mollie's webhook cannot send a password.
              exemptPaths = [
                "/api/health"
                "/api/tickets/webhook"
              ];
              realm = "Orakel staging";
            };
            probePaths = [ "/api/health" ];
          };
        };
      }

      (lib.optionalAttrs haveModule {
        services.orakel = {
          enable = true;
          appEnv = "production";
          publicAddress = "https://${cfg.production.domain}";
          backendPort = ports.production.backend;
          frontend.port = ports.production.frontend;
          environmentFile = secretPaths.orakelProductionEnv;
          mollie.apiKeyFile = secretPaths.orakelProductionMollie;
          revalidate.secretFile = secretPaths.orakelProductionRevalidate;
          # Off until the owner opens the site, and then only the cut-over steps turn it on.
          schedulerEnabled = cfg.production.open;
          emailAllowlist = lib.optionals (!cfg.production.open) cfg.production.emailAllowlist;
          # With the allow-list in the env file the backend must not start while the site is
          # closed and the file has none; an open site is not limited and not guarded.
          emailAllowlistRequired = lib.mkIf (inEnv && !cfg.production.open) true;
          trustedProxies = cfg.trustedProxies;
          smtp = cfg.smtp;
          turnstileSiteKey = siteKey cfg.production.turnstileSiteKey;

          instances.staging = {
            enable = true;
            # Production mode with a Mollie test key, and its own SECRET_KEY in its own env file.
            appEnv = "production";
            allowTestPaymentKey = true;
            publicAddress = "https://${cfg.staging.domain}";
            backendPort = ports.staging.backend;
            frontend.port = ports.staging.frontend;
            package = stagingPackages.orakel;
            frontend.package = stagingFrontend;
            environmentFile = secretPaths.orakelStagingEnv;
            mollie.apiKeyFile = secretPaths.orakelStagingMollie;
            revalidate.secretFile = secretPaths.orakelStagingRevalidate;
            schedulerEnabled = false;
            emailAllowlist = cfg.staging.emailAllowlist;
            # Staging never mails real visitors: it does not start without an allow-list.
            emailAllowlistRequired = lib.mkIf inEnv true;
            trustedProxies = cfg.trustedProxies;
            smtp = cfg.smtp;
            turnstileSiteKey = siteKey cfg.staging.turnstileSiteKey;
          };
        };
      })
    ]
  );
}
