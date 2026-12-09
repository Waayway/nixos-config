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
#   - `production.open`: false (the default) keeps the scheduler off and mail limited to
#     `production.emailAllowlist`; flipping it to true is the one edit that opens the site;
#   - `smtp.*`, `<instance>.turnstileSiteKey`, `<instance>.emailAllowlist`: values only the
#     owner can give, no defaults; evaluation stops until they are set;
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
      env = "env"; # SECRET_KEY, SMTP_PASSWORD, TURNSTILE_SECRET as KEY=VALUE lines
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

  # The owner's values that the application refuses to start production without.
  missing =
    lib.optional (cfg.smtp.host == null) "hosting.orakel.smtp.host"
    ++ lib.optional (cfg.smtp.user == null) "hosting.orakel.smtp.user"
    ++ lib.optional (cfg.smtp.fromEmail == null) "hosting.orakel.smtp.fromEmail"
    ++ lib.optional (
      cfg.production.turnstileSiteKey == null
    ) "hosting.orakel.production.turnstileSiteKey"
    ++ lib.optional (cfg.staging.turnstileSiteKey == null) "hosting.orakel.staging.turnstileSiteKey";
in
lib.optionalAttrs hostPlatform.isLinux {
  options.hosting.orakel = {
    enable = lib.mkEnableOption "Orakel Theater, production and staging, behind this host's public Traefik";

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
          only `emailAllowlist`. true: the scheduler runs and the allow-list is dropped. The
          one edit that makes production behave like production.
        '';
      };
      emailAllowlist = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Addresses production may mail while it is not `open`. Needed (non-empty) until then.";
      };
      turnstileSiteKey = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "TURNSTILE_SITE_KEY for the production hostname. The owner's value; no default.";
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
        description = "Addresses staging may mail. Always needed (non-empty): staging must never mail real visitors.";
      };
      turnstileSiteKey = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "TURNSTILE_SITE_KEY for the staging hostname. The owner's value; no default.";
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
            assertion = cfg.staging.emailAllowlist != [ ];
            message = "hosting.orakel.staging.emailAllowlist must not be empty: staging must never mail real visitors (a list only the owner can give).";
          }
          {
            assertion = cfg.production.open || cfg.production.emailAllowlist != [ ];
            message = "hosting.orakel.production.emailAllowlist must not be empty while production is not open: until then it may mail only that list (a list only the owner can give).";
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
          trustedProxies = cfg.trustedProxies;
          smtp = cfg.smtp;
          turnstileSiteKey = cfg.production.turnstileSiteKey;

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
            trustedProxies = cfg.trustedProxies;
            smtp = cfg.smtp;
            turnstileSiteKey = cfg.staging.turnstileSiteKey;
          };
        };
      })
    ]
  );
}
