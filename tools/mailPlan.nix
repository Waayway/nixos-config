# Renders the two `stalwart-cli apply` plans mail.nix's unit needs to bring a
# Stalwart 1.x server from "config.json does not exist yet" to the state
# hosting.mail declares, and keep it there on every later start. Generalised
# from the slice D1 spike (`/var/lib/hermes/workspace/odoo-mail-peppol/spike-stalwart1/plan.nix`;
# report `reports/slice-d1.md`) with DKIM, the relay and the admin role added,
# and re-verified against a live 1.2.0 server outside any VM (slice E1).
#
# Two plans, for the same reason as the spike: the `Bootstrap` singleton
# (crates/jmap/src/registry/mapping/bootstrap.rs) can only be updated while the
# registry store is still "ephemeral" (`is_bootstrap_mode() ==
# store.is_ephemeral()`, crates/store/src/build/registry.rs). Every start after
# the first answers that update with "This operation is only allowed in
# bootstrap mode", which the unit treats as expected, not a failure - that is
# the whole idempotency story for the bootstrap half.
#
# The main plan is safe to run on every start: every object in it is written
# with `upsert` (matched on an explicit, stable key) or `reconcile` (the given
# objects become the *entire* set of that type; NetworkListener and Certificate
# have no business key of their own, which is also why they need the module's
# conditional post-apply restart - see mail.nix). `PasswordCredential.secret`
# (crates/registry/src/schema/structs.rs) is a plain `String`, not the
# `SecretText` tagged union every other secret-shaped field here uses - so this
# generator emits a `@@secret:NAME@@` token for it instead of the password, and
# the unit's ExecStartPre is what turns the token into the real byte, in a file
# under /run that nothing but this unit and root can read, immediately before
# `apply` runs and never written to the Nix store (mail.nix).
{ lib }:
let
  # List<T>/Set<T>/Map<T> all serialise through the registry's JSON patch layer
  # as a JSON *object* keyed by an arbitrary string, not a JSON array
  # [spike/E1, confirmed again live against 1.2.0: a plain array in their place
  # is rejected with "Invalid value for object property"]. listOf numbers its
  # keys like the old TOML array-of-tables did; setOf is for a Set/Map<T> where
  # the key doesn't need to be stable.
  listOf = items: lib.listToAttrs (lib.imap0 (i: v: lib.nameValuePair (toString i) v) items);
  setOf = items: lib.genAttrs items (_: true);

  # A constant Expression (no if/then branches) - the JSON form of the old
  # TOML `{ else = "..."; }` if-block tail.
  constExpr = value: {
    match = { };
    "else" = value;
  };

  # An Expression with if/then branches before the constant else, the same
  # shape `session.auth.must-match-sender` used in the 0.15.5 module, as JSON
  # instead of TOML array-of-tables.
  ifExpr = branches: elseValue: {
    match = listOf (
      map (b: {
        "if" = b.if_;
        "then" = b.then_;
      }) branches
    );
    "else" = elseValue;
  };

  file = path: {
    "@type" = "File";
    filePath = path;
  };

  secretToken = name: "@@secret:${name}@@";
in
{
  inherit
    listOf
    setOf
    constExpr
    ifExpr
    file
    secretToken
    ;

  # Plan 1: leaves bootstrap mode. A no-op (rejected by the server, ignored by
  # the unit) on every start after the first.
  mkBootstrapPlan =
    {
      hostName,
      domain,
      pgSocketDir,
      pgDatabase,
      pgUser,
      pgPoolMaxConnections,
    }:
    [
      {
        "@type" = "update";
        object = "Bootstrap";
        value = {
          defaultHostname = hostName;
          defaultDomain = domain;
          requestTlsCertificate = false; # this host's certificate comes from Traefik/files, not ACME
          generateDkimKeys = false; # DKIM is its own DkimSignature object below, Manual
          dataStore = {
            "@type" = "PostgreSql";
            host = pgSocketDir; # a path, not a host name: peer auth over the unix socket, as in 0.15.5
            port = 5432; # ignored for a socket-directory host, kept because the field is not optional
            database = pgDatabase;
            authUsername = pgUser;
            # Against Odoo's db_maxconn and PostgreSQL's max_connections, same
            # as 0.15.5's `store.db.pool.max-connections` - the eval check
            # holds the three together.
            poolMaxConnections = pgPoolMaxConnections;
          };
          directory = {
            "@type" = "Internal";
          };
        };
      }
    ];

  # Plan 2: idempotent, run after every start once the HTTP listener answers.
  # accounts: [ { login, secretName, aliases, sendAsAnyLocalAddress, admin } ].
  # login is the Stalwart principal name (lower-case/dash); secretName is the
  # camelCase opnix/credential name mail.nix derives from it - kept separate
  # because the plan's @@secret:...@@ token has to match the credential name
  # the unit's prepare script substitutes, not the principal name. The primary
  # address is always exactly "<login>@<domain>" (Account.emailAddress is
  # server-computed, read-only - mail.nix asserts hosting.mail.accounts.*.address
  # agrees, since that option can no longer point anywhere else).
  # relay: null, or { host, port, username, authSecretFile }.
  mkMainPlan =
    {
      domain,
      accounts,
      smtpPort,
      submissionPort,
      imapsPort,
      httpBind, # "127.0.0.1:8080"
      certFile,
      keyFile,
      dkimSelector,
      dkimKeyFile,
      relay,
      dnsServers,
    }:
    let
      sendAsAny = map (a: a.login) (lib.filter (a: a.sendAsAnyLocalAddress) accounts);
    in
    [
      {
        "@type" = "upsert";
        object = "Domain";
        matchOn = [ "name" ];
        # The key is an arbitrary plan-local label, not an object id: a
        # reference elsewhere is literally "#" + this string [spike/E1, live:
        # stalwart-cli rejects "#domain-main" as "unresolved" unless the
        # producing op's own value key is spelled "domain-main"]. Works whether
        # this op creates the domain or an upsert matches an existing one, so
        # every "#domain-main" reference below resolves on every start.
        value = {
          "domain-main" = {
            name = domain;
            enable = true;
            certificateManagement = {
              "@type" = "Manual";
            };
            dkimManagement = {
              "@type" = "Manual";
            };
            dnsManagement = {
              "@type" = "Manual";
            };
            # No catchAllAddress: the owner decision (Q19, unknown recipients
            # refused at RCPT). Omitted entirely rather than set to null, which
            # is also its default.
          };
        };
      }
      {
        "@type" = "reconcile";
        object = "Certificate";
        # Certificate's schema-declared "label" (match-by-default) property is
        # `subjectAlternativeNames` - read-only, computed from the PEM once
        # saved, so a plan can never supply it and a reconcile with no matchOn
        # fails with "match property `subjectAlternativeNames` is missing from
        # the object body" [spike, run 1]. The wildcard `matchOn: "*"`
        # (whole-value match) does not work either: it only compares fields the
        # schema calls a "comparable scalar", and both of Certificate's own
        # input fields (certificate, privateKey) are File/SecretText unions,
        # neither of which is one - "no comparable properties to match on"
        # [spike, run 2]. An *explicit* Props matchOn skips that scalar check
        # (it only applies to the wildcard path), so naming the field directly
        # works, and because its value is the File *pointer* (a constant path),
        # not the PEM bytes, it stays the same object across a certificate
        # renewal too - re-verified live, E1.
        matchOn = [ "certificate" ];
        value = {
          "cert-main" = {
            certificate = file certFile;
            privateKey = file keyFile;
          };
        };
      }
      {
        "@type" = "update";
        object = "SystemSettings";
        value = {
          # Clients here never send SNI, so without this the TLS listeners
          # would have no certificate to offer at all - the equivalent of
          # 0.15.5's `certificate.default.default = true`.
          defaultCertificateId = "#cert-main";
        };
      }
      {
        "@type" = "reconcile";
        # No matchOn: NetworkListener's natural label is its own `name`
        # [live, E1: a second apply of the same set matched the existing
        # objects with no churn]. insert_safe_defaults inserts a default set
        # (smtp:25, submissions:465, imaps:993, pop3s:995, sieve:4190,
        # https:443, http:8080) on any start with zero NetworkListener objects
        # - this reconcile is what destroys that set on the first real apply,
        # which mail.nix's unit detects to self-restart (see its header).
        object = "NetworkListener";
        value = listOf [
          {
            name = "smtp";
            bind = setOf [ "[::]:${toString smtpPort}" ];
            protocol = "smtp";
            useTls = false;
            implicitTls = false;
          }
          {
            name = "submission";
            bind = setOf [ "[::]:${toString submissionPort}" ];
            protocol = "smtp";
            useTls = true; # certificate available for STARTTLS
            implicitTls = false; # STARTTLS, not implicit TLS from the first byte
          }
          {
            name = "imaps";
            bind = setOf [ "[::]:${toString imapsPort}" ];
            protocol = "imap";
            useTls = true;
            implicitTls = true;
          }
          {
            name = "http";
            bind = setOf [ httpBind ];
            protocol = "http";
            useTls = false;
          }
        ];
      }
      {
        "@type" = "update";
        object = "MtaStageAuth";
        value = {
          # Upstream's own default under `local_port != 25` carries over
          # unchanged in spirit: authentication is required on every listener
          # that is not the plain inbound SMTP one.
          require = constExpr "local_port != ${toString smtpPort}";
          # 0.15.5's own comment for this exact exemption named its source:
          # "`authenticated_as` is the login (crates/smtp/src/inbound/auth.rs),
          # available at MAIL FROM" - true there, but 1.x's `Internal`
          # directory computes `Account.emailAddress` as `<login>@<domain>`
          # itself (no separate login-vs-address distinction any more -
          # mail.nix's own header), so `authenticated_as` may now hold the
          # full address instead of the bare login. Matching both forms here
          # is the honest fix until one is confirmed live and the other
          # deleted (see the report for which).
          mustMatchSender =
            if sendAsAny == [ ] then
              constExpr "true"
            else
              ifExpr [
                {
                  if_ = lib.concatMapStringsSep " || " (
                    m: "authenticated_as == '${m}' || authenticated_as == '${m}@${domain}'"
                  ) sendAsAny;
                  then_ = "false";
                }
              ] "true";
        };
      }
      {
        "@type" = "update";
        object = "MtaStageRcpt";
        value = {
          # No open relay, but a signed-in account may send to any domain: the
          # same expression as upstream's own default, and 0.15.5's
          # (`!is_empty(authenticated_as)`). A constant `false` here (this
          # module's first 1.x port) refused every authenticated submission to
          # a recipient outside the domain: a reply from the webmail, and
          # every mail Odoo sends to a customer ("Relay not allowed", found on
          # hestia's first real use, 2026-12-07).
          allowRelaying = ifExpr [
            {
              if_ = "!is_empty(authenticated_as)";
              then_ = "true";
            }
          ] "false";
        };
      }
      {
        # The design doc assumed `insert_safe_defaults` leaves this singleton
        # at its schema default (`Disabled`), so the module would need no op
        # for it at all - wrong, caught live (slice E2, VM run 1): a
        # from-scratch install *and* every later restart logged four fresh
        # "Resource error ... Failed to download ASN/Geo data" events against
        # github.com/sapics/ip-location-db, the same owner decision 0.15.5's
        # `asn.type = "disable"` already made (one third-party CDN dependency
        # and a GeoIP/ASN table in memory on every start, for no feature this
        # host uses) and that this port had dropped by assuming it for free.
        "@type" = "update";
        object = "Asn";
        value = {
          "@type" = "Disabled";
        };
      }
      {
        "@type" = "upsert";
        object = "Account";
        # Not `reconcile`: this is a real, documented regression from 0.15.5's
        # memory directory, where `hosting.mail.accounts` really was the whole
        # truth (removing one here made it gone after the next restart). A
        # `reconcile` here would also destroy the one-time administrator
        # account Internal-directory bootstrap creates, whose blast radius on
        # the domain it owns was not exercised - see the report. So today,
        # removing an account from `hosting.mail.accounts` stops this module
        # from updating it, but does not delete it from Stalwart; that needs a
        # manual `stalwart-cli delete Account <id>`.
        matchOn = [
          "name"
          "domainId"
        ];
        value = lib.listToAttrs (
          map (
            a:
            lib.nameValuePair "acct-${a.login}" (
              {
                "@type" = "User";
                name = a.login;
                domainId = "#domain-main";
                aliases = listOf (map (addr: { address = addr; }) a.aliases);
                credentials = listOf [
                  {
                    "@type" = "Password";
                    secret = secretToken a.secretName;
                  }
                ];
              }
              # Default role is "User"; the web interface needs "Admin" to sign
              # in at all [live, E1: stalwart-cli snapshot of the one-time
              # bootstrap admin account showed `"roles":{"@type":"Admin"}`,
              # re-verified by creating an ordinary account with the same
              # value and signing it in].
              // lib.optionalAttrs a.admin {
                roles = {
                  "@type" = "Admin";
                };
              }
            )
          ) accounts
        );
      }
      {
        "@type" = "upsert";
        object = "DkimSignature";
        # domainId + selector: DkimSignature has no `name` of its own
        # [live, E1: `describe DkimSignature`]. Every other field
        # (canonicalization, headers, report, stage, ...) has a server default
        # that a bare {domainId, selector, privateKey} create leaves alone
        # [live, E1: a minimal create of this shape succeeded].
        matchOn = [
          "domainId"
          "selector"
        ];
        value = {
          "dkim-main" = {
            "@type" = "Dkim1RsaSha256";
            domainId = "#domain-main";
            selector = dkimSelector;
            privateKey = file dkimKeyFile;
          };
        };
      }
      {
        "@type" = "reconcile";
        object = "Tracer";
        # Tracer has no natural label (`describe` warns "objects will be
        # matched by value" under the wildcard, which in turn only compares
        # "comparable scalar" fields and churns a fresh id every apply even
        # when nothing changed - verified live, E1: the Certificate matchOn
        # problem all over again, but silent instead of a hard error). An
        # explicit matchOn of ["level"] is idempotent because this module
        # only ever declares one tracer per level [live, E1: re-applying the
        # same two-tracer plan reported "updated: 2, created: 0" both times].
        # Without this reconcile the server's own default is a single `Log`
        # tracer to a *file* under /var/log/stalwart - nothing reaches the
        # journal at all [live, E1] - which is why mail.nix's unit, and the
        # VM test's journal assertions, depend on this object existing.
        matchOn = [ "level" ];
        value = {
          # The journal tracer: still the one that maps Stalwart's own levels
          # onto journald priorities, so `journalctl -p err -u stalwart` works.
          "0" = {
            "@type" = "Journal";
            enable = true;
            level = "info";
          };
          # journald only accepts field names made of A-Z, 0-9 and `_`
          # [crates/trc/src/event/enums.rs: Key is camelCase], so it drops
          # every keyed detail of an event (details, reason, url, ...) and
          # keeps only the bare description - unchanged from 0.15.5
          # (docs/mail.md). The console tracer writes the whole line, keys
          # included, to stderr, which systemd puts in the journal too; `warn`
          # only repeats what is worth reading twice.
          "1" = {
            "@type" = "Stdout";
            enable = true;
            level = "warn";
            ansi = false;
          };
        };
      }
    ]
    ++ lib.optionals (relay != null) [
      {
        "@type" = "upsert";
        object = "MtaRoute";
        matchOn = [ "name" ]; # MtaRoute's own create-only label [live, E1: `describe MtaRoute`]
        value = {
          "route-relay" = {
            "@type" = "Relay";
            name = "relay";
            host = relay.host;
            port = relay.port;
            protocol = "smtp";
            implicitTls = false; # 587 is STARTTLS, not implicit TLS from the first byte
            authUsername = relay.username;
            # A File pointer, not the @@secret:...@@ token: MtaRoute.authSecret
            # is SecretKeyOptional (the SecretText-shaped union), unlike
            # Account's PasswordCredential.secret - so this one never needs the
            # runtime substitution, and never sits in the plan as plaintext.
            authSecret = file relay.authSecretFile;
          };
        };
      }
      {
        "@type" = "upsert";
        object = "MtaTlsStrategy";
        matchOn = [ "name" ];
        value = {
          "tls-relay" = {
            name = "relay";
            startTls = "Required"; # no downgrade: this hop carries the relay credentials
          };
        };
      }
      {
        "@type" = "update";
        object = "MtaOutboundStrategy";
        value = {
          route = ifExpr [
            {
              if_ = "is_local_domain('*', rcpt_domain)";
              then_ = "'local'";
            }
          ] "'relay'";
          tls = constExpr "'relay'";
        };
      }
    ]
    ++ lib.optionals (dnsServers != [ ]) [
      {
        # Stalwart's own default (the schema's `DnsResolver.Default` variant)
        # queries the system resolver, which on hestia is systemd-resolved's
        # stub (127.0.0.53, search domain from the Tailscale netmap) racing
        # a flapping Tailscale DNS (100.100.100.100) - live, every outbound
        # lookup (MX, MTA-STS, TLS-RPT) and inbound SPF/DMARC lookup took
        # exactly 15s and the MX lookup failed outright, so no mail could
        # leave. The owner applied this by hand on hestia (2026-12-07,
        # stalwart-cli 2.0.0 against 1.2.0) - this is that exact shape, now
        # owned by the module. `port` is always 53 here: nothing in
        # `hosting.mail.dnsServers` (a bare list of IPs) can express a
        # different one, and nothing has needed one yet.
        "@type" = "update";
        object = "DnsResolver";
        value = {
          "@type" = "Custom";
          servers = listOf (
            map (addr: {
              protocol = "udp";
              address = addr;
              port = 53;
            }) dnsServers
          );
        };
      }
    ];

  # Plan 3 (optional, slice E3b): the webmail `Application` + `Action/UpdateApps`.
  # Deliberately its own plan, applied by its own `stalwart-cli apply` call, never the
  # main plan's: `Action/UpdateApps` re-fetches *every* registered Application, not just
  # this one - including Stalwart's own built-in web admin UI default, still fetched
  # from GitHub (module header, "Not done in this slice") - and a slow or failing fetch
  # of that unrelated resource must not fail this call's *process exit code*, which
  # (live, E3b run 1) it does: in a VM with no internet, the built-in default's fetch
  # blocked Stalwart's own JMAP handler long enough that this very call's own HTTP
  # request to it timed out, reporting `"status":"error"` for the `Action` op and a
  # non-zero exit despite every other op in the batch (including this one's own
  # `Application`) having applied cleanly. Mixed into the main, no-`--continue-on-error`
  # plan, that would crash-loop mail delivery over a resource that has nothing to do
  # with it; kept separate, mail.nix's apply script can let this one fail loudly without
  # failing the unit (`mail.nix`'s own comment on the call site).
  # webmailApp: { description, resourceUrl, urlPrefix }.
  mkWebmailPlan =
    { webmailApp }:
    [
      {
        # Application has no documented business key of its own [live docs,
        # LITE-README.md: the install recipe plainly `create`s one, on the
        # assumption of a fresh server] - urlPrefix is the one field this
        # module can guarantee is unique and stable across re-applies, and an
        # *explicit* matchOn skips the "comparable scalar" check a wildcard
        # match would fail here (urlPrefix is a Set<string>, not a scalar) -
        # the same reasoning as Certificate's own matchOn in mkMainPlan.
        "@type" = "upsert";
        object = "Application";
        matchOn = [ "urlPrefix" ];
        value = {
          "app-webmail" = {
            description = webmailApp.description;
            resourceUrl = webmailApp.resourceUrl;
            urlPrefix = setOf [ webmailApp.urlPrefix ];
          };
        };
      }
      {
        # "Creating [the Application] alone mounts nothing... Stalwart only
        # downloads bundles when the 'update applications' action runs, or
        # when it restarts" [live docs, LITE-README.md "Install"] - so this
        # action is what actually (re-)mounts it. `resourceUrl` is a file://
        # path into the Nix store, so *this* Application's own share of the
        # work never refetches over the network - the module header's own
        # caveat is entirely about the *other*, pre-existing Application this
        # action also happens to touch.
        "@type" = "create";
        object = "Action";
        value = {
          "act-update-apps" = {
            "@type" = "UpdateApps";
          };
        };
      }
    ];

  # Plan 4 (slice F1): makes the just-applied main plan take live effect.
  # `stalwart-cli apply` only writes registry objects; the running process's
  # `Core` (session/MTA/listener settings it reads, including
  # MtaStageRcpt.allowRelaying) is rebuilt only by an explicit reload
  # (crates/common/src/cache/reload.rs: `reload_registry` -> `Core::parse` ->
  # `self.inner.shared_core.store(core.into())`) - confirmed from the 1.2.0
  # source, not guessed: `Action::ReloadSettings` is a tuple variant of
  # `ReloadSettingsResult { warnings: Map<String> }`, itself `#[serde(default)]`,
  # so a bare `{"@type":"ReloadSettings"}` with no body is a complete, valid
  # `create` (crates/registry/src/schema/structs.rs,
  # crates/jmap/src/registry/mapping/action.rs's `action_set`). Idempotent and
  # cheap (mail.nix's own comment on the call site says why it always runs,
  # not just when the module suspects a change) - unlike `Action::UpdateApps`
  # above, this never touches the network, so it carries none of that op's
  # failure modes.
  mkReloadPlan = [
    {
      "@type" = "create";
      object = "Action";
      value = {
        "act-reload" = {
          "@type" = "ReloadSettings";
        };
      };
    }
  ];
}
