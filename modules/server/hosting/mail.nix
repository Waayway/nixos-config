# Stalwart (nixpkgs `services.stalwart`, 0.15.5 here) as the mail server for
# vanwaaijproductions.com on the app-hosting node, beside Odoo
# (modules/server/hosting/odoo.nix) and the PostgreSQL that Odoo already runs.
# Plan: docs/plans/2026-11-30-odoo-mail-peppol-design.md, operator's manual:
# docs/mail.md. NixOS only.
#
# Every setting below was checked against the 0.15.5 source, not against the
# website of a newer release; docs/mail.md names the file each one comes from.
# Three findings shaped the module:
#
#  1. Stalwart keeps settings in two places. Keys matching `config.local-keys`
#     (by default `store.*`, `directory.*`, `server.*`, `certificate.*`,
#     `tracer.*`, `authentication.fallback-admin.*`, `cluster.*` and the five
#     `storage.*` selectors) are read from the configuration file; everything
#     else lives in its data store. The file still wins for the keys it sets -
#     the database is merged with `config.keys.entry(key).or_insert(value)`
#     (crates/common/src/manager/boot.rs) - but Stalwart logs one
#     "Database key defined in local configuration" warning per such key at
#     every start. Those warnings are expected here; they are the price of a
#     declarative configuration, and `config.local-keys` is deliberately left
#     alone (overriding it means restating upstream's defaults, and a key
#     wrongly declared local is written back to the configuration file, which
#     is in the read-only Nix store).
#  2. Accounts are declarative with the `memory` directory
#     (crates/directory/src/backend/memory/config.rs): `directory.<id>.type =
#     "memory"` plus `principals.<id>.{name,class,email,secret,...}`, where the
#     first `email` entry is the primary address and the rest are aliases. The
#     passwords are read out of the file with a `%{file:...}%` macro, so no
#     secret value is in the store. The price is that accounts can no longer be
#     edited through the web interface: a mailbox is added here and applied.
#  3. The configuration file carries no secret. `services.stalwart.credentials`
#     hands the opnix files to systemd (read by PID 1, so the opnix files stay
#     root-only, as in the Odoo module), and the pre-start script below copies
#     them into a tmpfs under /run with the trailing newline removed, because
#     Stalwart compares the file's bytes with the password as typed
#     (crates/directory/src/core/secret.rs: the last branch of
#     `verify_secret_hash` is `hashed_secret == secret`).
#
# Memory on hestia (3.8 GB shared with ~0.75 GB of base system, PostgreSQL and
# Odoo's 2 G cgroup): `MemoryHigh` only, no `MemoryMax`. Over the limit the
# kernel reclaims and throttles this cgroup instead of killing it, which for a
# mail server means slow rather than lost. The number is an estimate (the
# design's 0.15 to 0.3 GB, with the stores in PostgreSQL rather than in
# Stalwart's own RocksDB, which is where a mail server usually spends its
# memory); measure it and replace it.
{
  config,
  lib,
  pkgs,
  hostPlatform,
  ...
}:
let
  cfg = config.hosting.mail;
  secretPaths = config.services.onepassword-secrets.secretPaths;

  # The PostgreSQL database and role. Equal to the service user on purpose:
  # peer authentication over the unix socket maps the one to the other, and
  # `ensureDBOwnership` requires the database to be named after its owner.
  database = "stalwart";

  # Listeners. 25 takes mail from the internet, 587 is submission (authenticated
  # over STARTTLS), 993 is IMAP over implicit TLS. No 465 (587 is enough for one
  # sender and one relay, and 465 is blocked outbound on this host anyway), no
  # plain 143, no POP3, no ManageSieve. The management interface, JMAP and the
  # web interface share one HTTP listener on loopback.
  smtpPort = 25;
  submissionPort = 587;
  imapsPort = 993;
  httpPort = 8080;
  publicPorts = [
    smtpPort
    submissionPort
    imapsPort
  ];

  dataDir = config.services.stalwart.dataDir;
  tlsDir = "${dataDir}/tls";
  dkimDir = "${dataDir}/dkim";
  # tmpfs, created and removed with the unit (RuntimeDirectory below).
  secretsDir = "/run/stalwart/secrets";

  # opnix secret names must be camelCase, so derive them once and let the
  # definition, the credential, the macro and the test share the derivation.
  camel =
    s:
    lib.concatMapStrings (w: lib.toUpper (builtins.substring 0 1 w) + builtins.substring 1 (-1) w) (
      lib.splitString "-" s
    );
  accountSecret = login: "mailAccount${camel login}";
  adminSecret = "mailAdminPassword";
  relaySecret = "mailRelayPassword";

  # `%{file:...}%` is expanded by Stalwart's configuration parser
  # (crates/utils/src/config/mod.rs, macro classes env, file and cfg) after the
  # file is read, so the store file holds the path and never the password.
  secretMacro = name: "%{file:${secretsDir}/${name}}%";

  # Every secret this host hands to Stalwart, as opnix name -> opnix path.
  credentials =
    lib.mapAttrs' (
      login: _: lib.nameValuePair (accountSecret login) secretPaths.${accountSecret login}
    ) cfg.accounts
    // {
      ${adminSecret} = secretPaths.${adminSecret};
    }
    // lib.optionalAttrs (cfg.relay != null) { ${relaySecret} = secretPaths.${relaySecret}; };

  # The logins that may use any address of the domain as the envelope sender.
  sendAsAny = lib.attrNames (lib.filterAttrs (_: a: a.sendAsAnyLocalAddress) cfg.accounts);

  # `principals.<id>.email`: the first entry is the primary address, the
  # others are aliases. No account carries the bare wildcard `@domain`: Odoo's
  # documented default addressing has no domain-wide catch-all, so an address
  # that matches no principal's address or alias is refused at RCPT time.
  # Stalwart's own catch-all lookup (`session.rcpt.catch-all`, on by default)
  # retries an unmatched address as `@<its domain>`
  # (crates/common/src/addresses.rs, `to_catch_all`/`rcpt`), finds no principal
  # with that address either, and the directory returns `RcptType::Invalid` -
  # which `crates/smtp/src/inbound/rcpt.rs` answers
  # `550 5.1.2 Mailbox does not exist.`. So the refusal needs no extra setting
  # here, only the absence of a wildcard principal.
  principals = lib.mapAttrs (
    login: a:
    {
      name = login;
      class = if a.admin then "admin" else "individual";
      email = [ a.address ] ++ a.aliases;
      secret = [ (secretMacro (accountSecret login)) ];
    }
    // lib.optionalAttrs (a.description != null) { description = a.description; }
  ) cfg.accounts;

  # A service's PATH is whatever systemd's default is, so both scripts below set
  # their own; the tools that matter are named with their store path anyway.
  # diffutils is in it for `cmp`, which NixOS does *not* put in a unit's default
  # PATH: without it the export below silently never recognises an unchanged
  # certificate and restarts Stalwart every time it runs.
  scriptPath = lib.makeBinPath [
    pkgs.coreutils
    pkgs.diffutils
    pkgs.gnugrep
  ];

  prepare = pkgs.writeShellScript "stalwart-prepare" ''
    set -euo pipefail
    export PATH=${scriptPath}
    umask 0077

    install -d -m 0700 ${secretsDir}

    # Every file this script writes is removed first: it then gives them a mode
    # that does not allow writing, and a second start (the runtime directory
    # survives a reload, the state directory survives everything) would
    # otherwise fail to truncate its own output and take the unit down with it.
    write_private() {
      rm -f "$1"
      cat > "$1"
      chmod "$2" "$1"
    }

    copy_secret() {
      src="$CREDENTIALS_DIRECTORY/$1"
      if [ ! -s "$src" ]; then
        echo "mail: credential $1 is missing or empty; refusing to start with an unset password" >&2
        exit 1
      fi
      # $(cat) drops the trailing newline a secret manager may have added:
      # Stalwart compares the file's bytes with the password as typed.
      printf '%s' "$(cat "$src")" | write_private ${secretsDir}/"$1" 0400
    }

    ${lib.concatMapStringsSep "\n" (n: "copy_secret ${lib.escapeShellArg n}") (
      lib.attrNames credentials
    )}

    # The DKIM key is generated here rather than in the store (a store path is
    # world-readable) and persists in the state directory, so the published DNS
    # record stays valid across rebuilds. Stalwart accepts both the PKCS#1 and
    # the PKCS#8 encoding of an RSA key
    # (crates/common/src/config/smtp/auth.rs: `from_rsa_pem` then
    # `from_pkcs8_pem`), so whichever `openssl genrsa` writes is fine.
    install -d -m 0700 ${dkimDir}
    key=${dkimDir}/${cfg.dkim.selector}.key
    if [ ! -s "$key" ]; then
      ${lib.getExe' pkgs.openssl "openssl"} genrsa -out "$key" ${toString cfg.dkim.keyBits}
      chmod 0400 "$key"
      echo "mail: generated a DKIM key in $key; publish ${dkimDir}/${cfg.dkim.selector}.dns as the DNS record" >&2
    fi

    # The value of the DNS TXT record, ready to paste (docs/mail.md). Rewritten
    # on every start, so it always matches the key next to it.
    # `openssl pkey` rather than `openssl rsa`, which writes "writing RSA key" to
    # stderr on every run and would put that in the journal at every start.
    {
      printf 'v=DKIM1; k=rsa; p='
      ${lib.getExe' pkgs.openssl "openssl"} pkey -in "$key" -pubout -outform PEM \
        | grep -v -- '-----' | tr -d '\n'
      printf '\n'
    } | write_private ${dkimDir}/${cfg.dkim.selector}.dns 0444
  '';

  # Traefik owns 80 and 443 on this host, so Stalwart cannot answer an HTTP-01
  # or TLS-ALPN-01 challenge itself, and DNS-01 is out because the zone is
  # edited by hand. So Traefik gets the certificate for the mail host (it is a
  # public site below, which is what makes its resolver ask for the name) and
  # this unit copies the pair out of Traefik's ACME store. The alternative -
  # `security.acme` with `listenHTTP` on a loopback port and a Traefik route for
  # `/.well-known/acme-challenge/` - cannot work: Traefik registers its own
  # challenge router with `Priority: math.MaxInt`
  # (3.7.13, pkg/provider/traefik/internal.go), so no file-provider router can
  # take that path from it unless the entrypoint sets `allowACMEByPass`, which
  # would put Traefik's own renewals at the mercy of our router instead.
  #
  # Failure modes: no DNS record for the mail host yet (or ACME failing) means
  # no certificate in the store, this unit writes nothing, and Stalwart runs
  # without a certificate - port 25 still takes mail in the clear, 587 refuses
  # PLAIN and LOGIN (they need `is_tls`, see the submission section in
  # docs/mail.md) and 993 fails the handshake. Traefik keeping the renewal to
  # itself means the export is at most one `PathChanged` behind.
  acmeStore = config.hosting.traefik.public.acme.storage;
  exportTls = pkgs.writeShellScript "stalwart-tls-export" ''
    set -euo pipefail
    export PATH=${scriptPath}
    umask 0077

    if [ ! -s ${acmeStore} ]; then
      echo "mail: ${acmeStore} does not exist yet; Traefik has no certificate for ${cfg.hostName}" >&2
      exit 0
    fi

    # Recursive descent rather than "<resolver>.Certificates[]", so the export
    # does not depend on the resolver's name. Traefik stores the PEM pair
    # base64-encoded in `certificate` and `key` next to `domain.main` and
    # `domain.sans` (3.7.13, pkg/provider/acme/provider.go, pkg/types/domains.go).
    entry=$(${lib.getExe pkgs.jq} -c --arg h ${cfg.hostName} '
      [ .. | objects
        | select((.domain|type) == "object" and has("certificate") and has("key"))
        | select(.domain.main == $h or ((.domain.sans // []) | index($h)))
      ] | last // empty' ${acmeStore})

    if [ -z "$entry" ]; then
      echo "mail: no certificate for ${cfg.hostName} in ${acmeStore} yet" >&2
      exit 0
    fi

    install -d -m 0755 -o ${config.services.stalwart.user} -g ${config.services.stalwart.group} ${tlsDir}
    tmp=$(mktemp -d --tmpdir=${tlsDir} .export.XXXXXX)
    trap 'rm -rf "$tmp"' EXIT

    printf '%s' "$entry" | ${lib.getExe pkgs.jq} -r .certificate | base64 -d > "$tmp"/cert.pem
    printf '%s' "$entry" | ${lib.getExe pkgs.jq} -r .key | base64 -d > "$tmp"/key.pem
    if [ ! -s "$tmp"/cert.pem ] || [ ! -s "$tmp"/key.pem ]; then
      echo "mail: the entry for ${cfg.hostName} in ${acmeStore} has an empty certificate or key" >&2
      exit 1
    fi

    if cmp -s "$tmp"/cert.pem ${tlsDir}/cert.pem && cmp -s "$tmp"/key.pem ${tlsDir}/key.pem; then
      exit 0
    fi

    # The certificate is public, the key is not; both are read by Stalwart.
    chown ${config.services.stalwart.user}:${config.services.stalwart.group} "$tmp"/cert.pem "$tmp"/key.pem
    chmod 0444 "$tmp"/cert.pem
    chmod 0400 "$tmp"/key.pem
    mv "$tmp"/cert.pem ${tlsDir}/cert.pem
    mv "$tmp"/key.pem ${tlsDir}/key.pem
    echo "mail: exported a new certificate for ${cfg.hostName}" >&2

    # Stalwart reads the certificate once, when its configuration is parsed: it
    # handles no SIGHUP (crates/utils/src/lib.rs, `wait_for_shutdown` listens
    # for SIGTERM and SIGINT only). `GET /api/reload/certificate` would do it
    # without a restart but needs an administrator's token over HTTP, so a
    # restart it is - seconds of downtime, and a sending server retries.
    ${lib.getExe' config.systemd.package "systemctl"} try-restart stalwart.service
  '';

  accountType = lib.types.submodule (
    { name, ... }:
    {
      options = {
        address = lib.mkOption {
          type = lib.types.str;
          default = "${name}@${cfg.domain}";
          defaultText = lib.literalExpression ''"''${name}@''${config.hosting.mail.domain}"'';
          description = "The mailbox's primary address; mail it sends is attributed to it.";
        };
        aliases = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          example = [ "info@example.org" ];
          description = ''
            Further addresses delivered to this mailbox, which it may also
            send from. This is how an Odoo alias (for example `invoices@`) is
            added once the owner creates it in Odoo: declare it as an alias
            of `catchall`, the mailbox Odoo reads (`docs/mail.md`).
          '';
        };
        sendAsAnyLocalAddress = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Exempt this login from `session.auth.must-match-sender`, so it may
            use an envelope sender it does not own. For Odoo, which sends on
            behalf of whatever address an invoice is issued from; a human
            mailbox never needs it.
          '';
        };
        admin = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Give the account Stalwart's administrator role (`class = \"admin\"`).";
        };
        description = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "What the mailbox is for; shown in Stalwart's interface.";
        };
        passwordReference = lib.mkOption {
          type = lib.types.str;
          default = "op://Homelab/stalwart-account-${name}/password";
          defaultText = lib.literalExpression ''"op://Homelab/stalwart-account-''${name}/password"'';
          description = ''
            1Password reference (opnix) of the mailbox password. Fetched to a
            root-only path, handed to the unit as a systemd credential and read
            from a tmpfs copy by Stalwart; never in the store.
            `docs/hestia-odoo-mail-secrets.md` lists the items.
          '';
        };
      };
    }
  );

  relayType = lib.types.submodule {
    options = {
      host = lib.mkOption {
        type = lib.types.str;
        example = "smtp.eu.mailgun.org";
        description = "The relay's host name; every message for a non-local domain is handed to it.";
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 587;
        description = ''
          The relay's submission port. 587 because Hetzner blocks outbound 25
          and 465 on this host (design 3.5, measured 2026-11-30).
        '';
      };
      username = lib.mkOption {
        type = lib.types.str;
        description = "The login Stalwart authenticates to the relay with (not a secret).";
      };
      passwordReference = lib.mkOption {
        type = lib.types.str;
        default = "op://Homelab/stalwart-relay/password";
        description = "1Password reference (opnix) of the relay's password.";
      };
    };
  };
in
lib.optionalAttrs hostPlatform.isLinux {
  options.hosting.mail = {
    enable = lib.mkEnableOption "Stalwart as this host's mail server, with its stores in the local PostgreSQL";

    domain = lib.mkOption {
      type = lib.types.str;
      default = "vanwaaijproductions.com";
      description = ''
        The mail domain. It is the domain of the accounts' addresses, which is
        what makes Stalwart treat it as local (`is_local_domain`, built from the
        addresses in the directory), the DKIM signing domain and the domain of
        the delivery reports Stalwart sends.
      '';
    };

    hostName = lib.mkOption {
      type = lib.types.str;
      default = "mail.vanwaaijproductions.com";
      description = ''
        The mail host's own name: the EHLO name Stalwart announces when it
        sends, the name in its SMTP greeting (`server.hostname`, which
        `server.connect.hostname` and `session.connect.greeting` default to) and
        the name on its TLS certificate. Needs an A record to this host, a
        matching PTR record, and it becomes a public Traefik site so that the
        certificate can be obtained at all.
      '';
    };

    accounts = lib.mkOption {
      type = lib.types.attrsOf accountType;
      default = { };
      example = lib.literalExpression ''
        {
          thijs = {
            address = "thijs@vanwaaijproductions.com";
            aliases = [ "info@vanwaaijproductions.com" ];
            admin = true;
          };
        }
      '';
      description = ''
        The mailboxes, by login name. Each becomes a principal of Stalwart's
        `memory` directory, so the set here is the whole truth: an account that
        is removed here is gone after the next start (its stored mail is not,
        until the account is purged).

        This module adds the three Odoo needs (`catchall`, `bounce` and the
        submission account `odoo`); `docs/mail.md` shows how to add a human
        mailbox. The login name is also part of an opnix secret name, so keep it
        to lower-case letters, digits and dashes.
      '';
    };

    relay = lib.mkOption {
      type = lib.types.nullOr relayType;
      default = null;
      example = lib.literalExpression ''
        {
          host = "smtp.example.net";
          username = "vanwaaijproductions";
        }
      '';
      description = ''
        Where outgoing mail for other domains goes. When set, every message for
        a domain that is not local is handed to this host with STARTTLS
        required and authentication; when null, Stalwart looks up the
        recipient's MX and delivers directly, which does not work from this
        host while Hetzner blocks outbound port 25 (hence the warning).
      '';
    };

    outbound25Open = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        The owner has had Hetzner lift the outbound port 25 limit for this
        host and checked it from hestia itself. Only silences the module's
        "no relay, Hetzner blocks 25" warning when `relay` is null; it does
        not change anything Stalwart is given - direct delivery to other
        domains' MX is Stalwart's own default whenever `relay` is null,
        whether or not the limit is actually lifted.
      '';
    };

    webmail = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        NOT IMPLEMENTED, and the place for it when it is. The owner has not
        chosen a webmail yet (he does not want Roundcube), so nothing is
        installed and setting this fails the evaluation on purpose rather than
        pretending. Whatever lands here gets its own module and its own public
        Traefik site for `webmail.<domain>`; this option only reserves the name
        so the host file does not have to change again.
      '';
    };

    memoryHigh = lib.mkOption {
      type = lib.types.str;
      default = "384M";
      description = ''
        `MemoryHigh` of stalwart.service - the point at which the kernel starts
        reclaiming this cgroup hard instead of killing it. No `MemoryMax`: a
        throttled mail server is slow, a killed one loses sessions. See the
        header for where the number comes from.
      '';
    };

    dkim = {
      selector = lib.mkOption {
        type = lib.types.str;
        default = "mail";
        description = ''
          The DKIM selector, i.e. the `<selector>._domainkey.<domain>` the
          public key is published under. Changing it makes the pre-start script
          generate a second key, and the old record can go once no mail signed
          with it is in flight.
        '';
      };
      keyBits = lib.mkOption {
        type = lib.types.ints.positive;
        default = 2048;
        description = ''
          Size of the generated RSA key. 2048 is the size every verifier is
          required to support, and the one the published record was measured
          against: its value is 410 characters, which already spans two of DNS's
          255-character strings (resolvers concatenate them, and Cloudflare's
          interface splits a long value itself). 4096 doubles that, which some
          DNS interfaces get wrong, for no gain a mail verifier cares about.
        '';
      };
    };

    adminPasswordReference = lib.mkOption {
      type = lib.types.str;
      default = "op://Homelab/stalwart-admin/password";
      description = ''
        1Password reference (opnix) of the password of Stalwart's fallback
        administrator (`authentication.fallback-admin`, login `admin`), which is
        how the queue and the logs are reached when no account can sign in.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.hosting.traefik.public.enable;
        message = ''
          hosting.mail needs hosting.traefik.public.enable: ${cfg.hostName} has
          to be a public site for Traefik's resolver to ask for its
          certificate, which is the certificate Stalwart serves on 587 and 993.
        '';
      }
      {
        assertion = cfg.webmail == null;
        message = ''
          hosting.mail.webmail is a placeholder: no webmail is implemented yet
          (the owner has not chosen one, and Roundcube is ruled out). See
          docs/mail.md.
        '';
      }
      {
        assertion = lib.all (login: builtins.match "[a-z0-9-]+" login != null) (lib.attrNames cfg.accounts);
        message = ''
          hosting.mail.accounts: login names must be lower-case letters, digits
          and dashes - they end up in a Stalwart principal name and in an opnix
          secret name (which has to be camelCase). Got:
          ${lib.concatStringsSep ", " (lib.attrNames cfg.accounts)}.
        '';
      }
    ];

    warnings = lib.optional (cfg.relay == null && !cfg.outbound25Open) ''
      hosting.mail.relay is null, so Stalwart delivers to other domains itself,
      over port 25. Hetzner blocks outbound 25 and 465 on hestia (measured
      2026-11-30, design section 3.5), so outgoing mail will sit in the queue
      until it expires. Set hosting.mail.relay (owner decision Q16), or set
      hosting.mail.outbound25Open once Hetzner has actually lifted the limit -
      docs/hestia-odoo-mail-owner-tasks.md.
    '';

    # The mailboxes Odoo needs. They are ordinary accounts on purpose: one
    # mechanism renders all of them, and the owner's own mailbox list (Q14) is
    # added beside them. mkDefault throughout, so a host can redirect any of it
    # without mkForce.
    hosting.mail.accounts = {
      catchall = {
        description = lib.mkDefault ''
          Odoo's reply address (catchall@<domain>): invoice-alias replies
          land here once the owner declares the alias, fetched over IMAP
        '';
      };
      bounce = {
        description = lib.mkDefault "Odoo's bounce mailbox: delivery failures, fetched over IMAP";
      };
      odoo = {
        sendAsAnyLocalAddress = lib.mkDefault true;
        description = lib.mkDefault "Odoo's submission account: outgoing mail on 587, nothing reads its mailbox";
      };
    };

    services.stalwart = {
      enable = true;
      # When this module was first enabled on a machine, which is what the
      # option means. Not config.system.stateVersion: that one may be raised
      # later, and it must not change where Stalwart keeps its data.
      stateVersion = "26.05";

      # Not `openFirewall`: it opens every port any listener binds, including
      # the HTTP one on loopback (it reads the port off the bind address). The
      # firewall below opens exactly the three that face the internet.
      openFirewall = false;

      inherit credentials;

      settings = {
        # One PostgreSQL store for everything: the data store, the blob store
        # (so message bodies are in it too), the full-text index and the
        # in-memory/lookup store, all of which `postgresql` can serve
        # (crates/store/src/config.rs). The point is the backup: one logical
        # dump of this database holds the mail, and the dump of Odoo's holds the
        # invoices, so neither is a live copy of a file-backed database
        # (RocksDB, which is upstream's default, cannot be copied while it
        # runs). The name `db` is upstream's: the nixpkgs module declares a
        # RocksDB store under it with mkDefault and points `storage.*` and
        # `directory.internal.store` at the name, so replacing the table keeps
        # all of that pointing at one store and leaves no RocksDB behind.
        store.db = lib.mkForce {
          type = "postgresql";
          inherit database;
          # A path, not a host name: tokio-postgres treats a bind address that
          # starts with a slash as a unix socket directory (0.7.16,
          # src/config.rs `host` -> `host_path`), which is what PostgreSQL's
          # `local all all peer` line authenticates, so there is no database
          # password to keep anywhere.
          host = "/run/postgresql";
          user = database;
          # Against Odoo's db_maxconn and PostgreSQL's max_connections; the
          # eval check holds the three together.
          pool.max-connections = 8;
          compression = "lz4";
        };

        # Upstream's defaults name "db" already; spelled out because a store
        # this module did not write would be a silent second database.
        storage = {
          data = "db";
          fts = "db";
          blob = "db";
          lookup = "db";
          directory = "static";
        };

        # The accounts. `memory` is the only directory Stalwart 0.15.5 can take
        # from a configuration file; `internal` (which the nixpkgs module also
        # declares, and which stays as the migration path) keeps its principals
        # in the database and is managed over HTTP instead.
        directory.static = {
          type = "memory";
          inherit principals;
        };

        server = {
          # The EHLO name and the greeting. Outgoing mail leaves as this host,
          # from an address of `domain`, which is what SPF and DKIM are
          # published for.
          hostname = cfg.hostName;

          listener = {
            smtp = {
              bind = [ "[::]:${toString smtpPort}" ];
              protocol = "smtp";
            };
            # Authentication is required here and refused on 25: upstream's
            # defaults are `session.auth.require = local_port != 25` and
            # mechanisms PLAIN and LOGIN only when `is_tls`, so submission is
            # authenticated and only after STARTTLS
            # (crates/common/src/config/smtp/session.rs).
            submission = {
              bind = [ "[::]:${toString submissionPort}" ];
              protocol = "smtp";
            };
            imaps = {
              bind = [ "[::]:${toString imapsPort}" ];
              protocol = "imap";
              tls.implicit = true;
            };
            # The management API, JMAP and the web interface. Loopback only:
            # Traefik reaches it from the same machine, and the public site
            # below refuses every path to everyone else. Nothing here is
            # anonymous - the API wants an access token and the fallback
            # administrator's password is the one below.
            http = {
              bind = [ "127.0.0.1:${toString httpPort}" ];
              protocol = "http";
              tls.enable = false;
            };
          };
        };

        # The pair the export unit writes. `default = true` makes it the
        # certificate for every name, which is right with one name on the host.
        certificate.default = {
          cert = "%{file:${tlsDir}/cert.pem}%";
          private-key = "%{file:${tlsDir}/key.pem}%";
          default = true;
        };

        # Reached through Traefik from loopback, so the client address Stalwart
        # blocks and rate-limits on has to come from the forwarded header. The
        # entrypoint does not trust a forwarded header from the internet
        # (modules/server/hosting/traefik.nix), so what arrives is Traefik's own.
        http.use-x-forwarded = true;

        authentication.fallback-admin = {
          user = "admin";
          secret = secretMacro adminSecret;
        };

        # DKIM. The name is upstream's convention and not decoration: the
        # default `auth.dkim.sign` is `['rsa-' + sender_domain, 'ed25519-' +
        # sender_domain]` for a local sender domain, and a name that resolves to
        # no signature is skipped, so this one signature signs everything this
        # domain sends and no further setting is needed. The key is generated
        # outside the store by the pre-start script; the headers it covers are
        # upstream's default (From, To, Date, Subject, Message-ID).
        signature."rsa-${cfg.domain}" = {
          algorithm = "rsa-sha256";
          private-key = "%{file:${dkimDir}/${cfg.dkim.selector}.key}%";
          domain = cfg.domain;
          selector = cfg.dkim.selector;
        };

        # Delivery reports and bounces come from this domain, rather than from
        # whatever the public suffix list makes of the host name.
        report.domain = cfg.domain;

        # Stalwart's journal tracer (upstream's default, which stays for the
        # priorities, so `journalctl -p err -u stalwart` keeps working) sends the
        # detail of an event in fields named `details`, `reason` and `key`.
        # journald only accepts field names made of A-Z, 0-9 and underscore, so
        # it drops all of them and the journal keeps nothing but the one-line
        # event description: "Configuration build error" without the key,
        # "Resource error" without the URL. That was measured in the VM test,
        # where it made the first failure unreadable. The console tracer writes
        # the whole line, keys included, to stderr, which systemd puts in the
        # journal. At `warn` it only repeats the lines that are worth reading
        # twice - a warning or an error - and leaves the per-message traffic to
        # the journal tracer alone.
        tracer.stdout = {
          type = "stdout";
          level = "warn";
          ansi = false;
        };

        # Two things the bundled spam filter resource switches on that this host
        # should not do. Both are database keys, so setting them here costs one
        # more "Database key defined in local configuration" warning each and the
        # file still wins. The VM test (tests/hestia-mail-vm.nix) is how they were
        # found: without these two lines Stalwart logs five error-level events at
        # every single start.
        #
        #  - `asn.type = "resource"` (spam-filter-2.0.5/spam-filter.toml) makes
        #    Stalwart fetch four CSV files from cdn.jsdelivr.net at every start
        #    and again every `asn.expires` (1 day) - 8.6 MiB measured
        #    2026-11-30, with `asn.max-size` allowing 100 MiB each - and keep the
        #    parsed address-to-ASN/country tables in memory, inside a 384M
        #    MemoryHigh on a 3.8 GB node. What it buys is an ASN and country
        #    annotation for some spam rules. Not worth a boot-time dependency on
        #    a CDN here; `"disable"` is upstream's own off switch
        #    (crates/common/src/config/network.rs).
        #    One start is not covered, and it cannot be from here: on the very
        #    first start, while `version.spam-filter` is still missing from the
        #    data store, Stalwart imports the whole resource into the live
        #    configuration with `insert` rather than `or_insert`
        #    (crates/common/src/manager/boot.rs), which overwrites this line for
        #    that start only - so hestia downloads the four files once, ever,
        #    and never again. Measured in the VM test, documented in
        #    docs/mail.md. Pinning `version.spam-filter` here to skip the import
        #    would also skip the forty-odd spam rules, which is worse.
        #  - `spam-filter.pyzor.enable` defaults to true against the host
        #    `public.pyzor.org` (crates/common/src/config/spamfilter.rs), which
        #    sends a SHA-1 digest of the body of every incoming message to a
        #    public third party over UDP. That is a decision about customer mail
        #    rather than a default to inherit. One line to turn back on, and it
        #    is in the owner's list; everything else in the spam filter stays on,
        #    including the DNSBLs, SPF/DKIM/DMARC and the STWT rules.
        asn.type = "disable";
        spam-filter.pyzor.enable = false;
      }
      // lib.optionalAttrs (sendAsAny != [ ]) {
        # Who may use an envelope sender they do not own. Upstream's default is
        # "nobody" (`must-match-sender = true`), and `authenticated_as` is the
        # login (crates/smtp/src/inbound/auth.rs), available at MAIL FROM.
        session.auth.must-match-sender = [
          {
            "if" = lib.concatMapStringsSep " || " (n: "authenticated_as == '${n}'") sendAsAny;
            "then" = "false";
          }
          { "else" = "true"; }
        ];
      }
      // lib.optionalAttrs (cfg.relay != null) {
        queue = {
          route.relay = {
            type = "relay";
            address = cfg.relay.host;
            inherit (cfg.relay) port;
            protocol = "smtp";
            # Upstream defaults this to true, which would expect TLS from the
            # first byte; 587 is STARTTLS.
            tls.implicit = false;
            auth = {
              username = cfg.relay.username;
              secret = secretMacro relaySecret;
            };
          };
          # STARTTLS is not optional towards the relay: it carries our
          # credentials. A single value rather than upstream's if-block, so
          # there is no "retry without TLS" path to fall down.
          tls.relay.starttls = "require";
          strategy = {
            route = [
              {
                "if" = "is_local_domain('*', rcpt_domain)";
                "then" = "'local'";
              }
              { "else" = "'relay'"; }
            ];
            tls = "'relay'";
          };
        };
      };
    };

    systemd.services.stalwart = {
      # The stores, the directory's principal ids and the queue all live in
      # PostgreSQL, and postgresql.target also pulls in postgresql-setup, which
      # is what creates this database and its role.
      after = [ "postgresql.target" ];
      requires = [ "postgresql.target" ];

      # Export the certificate once at boot as well, before Stalwart reads its
      # configuration: a renewal that happened while this host was down fires no
      # path event. `wants`, not `requires`: no certificate yet is a degraded
      # mail server, not a reason not to have one.
      wants = [ "stalwart-tls.service" ];

      serviceConfig = {
        # Merged with the nixpkgs module's own entry (which creates the data
        # directory); neither depends on the other.
        ExecStartPre = [ "${prepare}" ];
        RuntimeDirectory = "stalwart";
        RuntimeDirectoryMode = "0700";

        MemoryHigh = cfg.memoryHigh;
        # Between PostgreSQL's -500 and Odoo's +500 (hosting/odoo.nix): the
        # database stays the one the kernel spares, and of the two services on
        # top of it Odoo is the one that grows, so it is reached for first.
        OOMScoreAdjust = 200;

        # The nixpkgs module already sandboxes this unit hard (ProtectSystem
        # strict, MemoryDenyWriteExecute, @system-service minus @privileged, no
        # capability but CAP_NET_BIND_SERVICE) and restarts it on failure after
        # five seconds, which is left alone.
      };
      # Five failures in five minutes mean something restarting will not fix.
      unitConfig = {
        StartLimitBurst = 5;
        StartLimitIntervalSec = 300;
      };
    };

    # Read by PID 1 for the credentials above, hence root-owned.
    services.onepassword-secrets.secrets =
      lib.mapAttrs' (
        login: a:
        lib.nameValuePair (accountSecret login) {
          reference = a.passwordReference;
          mode = "0400";
          owner = "root";
          services = [ "stalwart" ];
        }
      ) cfg.accounts
      // {
        ${adminSecret} = {
          reference = cfg.adminPasswordReference;
          mode = "0400";
          owner = "root";
          services = [ "stalwart" ];
        };
      }
      // lib.optionalAttrs (cfg.relay != null) {
        ${relaySecret} = {
          reference = cfg.relay.passwordReference;
          mode = "0400";
          owner = "root";
          services = [ "stalwart" ];
        };
      };

    # Its own database and role in the PostgreSQL this host already runs for
    # Odoo. The version is deliberately *not* set here: nixpkgs' own module
    # defines `services.postgresql.package` with mkDefault in its config section
    # (chosen from system.stateVersion), so a second mkDefault is a conflict of
    # equal priorities and the host stops evaluating with "defined multiple
    # times" - which hestia hid, because hosting/odoo.nix pins 17 without
    # mkDefault and that plain definition outranks both. There is one cluster on
    # the host, so whoever needs a specific major pins it (the Odoo module does);
    # Stalwart does not care, and a mail-only host gets the one nixpkgs picks.
    services.postgresql = {
      enable = true;
      ensureDatabases = [ database ];
      ensureUsers = [
        {
          name = database;
          ensureDBOwnership = true;
        }
      ];
    };

    # Exactly the ports that face the internet. The HTTP listener is on
    # loopback and stays out.
    networking.firewall.allowedTCPPorts = publicPorts;

    systemd.services.stalwart-tls = {
      description = "Export ${cfg.hostName}'s certificate from Traefik to Stalwart";
      # Only useful once Traefik has run; `try-restart` makes the Stalwart
      # restart a no-op while Stalwart is down.
      after = [ "traefik.service" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${exportTls}";
      };
    };

    # Traefik writes the whole ACME store back whenever it obtains or renews a
    # certificate, so watching the file catches a renewal without a timer.
    systemd.paths.stalwart-tls = {
      description = "Watch Traefik's ACME store for ${cfg.hostName}'s certificate";
      wantedBy = [ "multi-user.target" ];
      pathConfig = {
        PathChanged = acmeStore;
        Unit = "stalwart-tls.service";
      };
    };

    # The public site exists for one reason: a `Host(...)` router is what makes
    # Traefik's Let's Encrypt resolver ask for this name, which is the
    # certificate Stalwart serves on 587 and 993. Nothing on it is served to
    # the internet - `denyPathPrefixes = [ "/" ]` puts the whole host behind the
    # loopback-only ipAllowList at priority 200, over the site's own router, so
    # the management interface and JMAP answer the node and nobody else.
    # `probePaths = [ ]` keeps the monitor from probing what always answers 403.
    hosting.traefik.public.sites.mail = {
      host = cfg.hostName;
      backend = "http://127.0.0.1:${toString httpPort}";
      denyPathPrefixes = [ "/" ];
      probePaths = [ ];
    };
  };
}
