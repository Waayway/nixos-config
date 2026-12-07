# Evaluation check of the mail module (modules/server/hosting/mail.nix, Stalwart
# 1.x) on hestia, which enables it, and of a server that does not (iris). As in
# tests/hestia-odoo.nix the asserts are relationships between the things the
# module wires together rather than a second copy of the values, so a changed
# port, domain or account name still has to be consistent everywhere.
#
# Unlike the 0.15.5 version of this check, there is no `services.stalwart.settings`
# tree to read back any more: everything Stalwart is actually told lives in a
# plan rendered to a runtime-only NDJSON file, invisible to the Nix evaluator by
# design (that is the point - no secret ever reaches the store). What *is*
# directly checkable without import-from-derivation: the module's own options,
# the systemd units it wires (credentials, memory, OOM, dependencies), the
# firewall, the opnix secret declarations, and - because `tools.mailPlan` is a
# pure function, not a derivation - calling it here with exactly the arguments
# `modules/server/hosting/mail.nix` itself computes from those same options and
# asserting on the *returned Nix value* (never on a rendered file). That is what
# proves: no account password is ever a literal in the plan (only a
# `@@secret:...@@` token); the admin role is set only for accounts with
# `admin = true`; must-match-sender exempts exactly the `sendAsAnyLocalAddress`
# accounts; the DKIM signature and the relay objects (when configured) carry the
# domain/selector/host they were given.
#
# The asserts run at evaluation: `nix eval .#checks.x86_64-linux.hestia-mail.drvPath`.
{
  pkgs,
  lib,
  tools,
  nixosConfigurations,
}:
let
  host = nixosConfigurations.hestia;
  hestia = host.config;
  cfg = hestia.hosting.mail;
  unit = hestia.systemd.services.stalwart;
  unitCfg = unit.serviceConfig;
  tlsUnit = hestia.systemd.services.stalwart-tls;
  site = hestia.hosting.traefik.public.sites.mail;
  secrets = hestia.services.onepassword-secrets;
  pg = hestia.services.postgresql;
  odoo = hestia.services.odoo.settings.options;

  ok = v: (builtins.tryEval (builtins.deepSeq v v)).success;
  extend = modules: (host.extendModules { inherit modules; }).config;
  sorted = lib.sort (a: b: a < b);

  # mail.nix's own port constants: not exposed as options (same as 0.15.5, a
  # plain `let` binding), so there is nothing to read them back from. Mirrored
  # here only as *inputs* to reconstruct the plan call mail.nix itself makes -
  # every assertion below is about the plan's structure, never about these
  # numbers.
  smtpPort = 25;
  submissionPort = 587;
  imapsPort = 993;
  httpPort = 8080;
  # Same mirroring, for mail.nix's own `webmailPublicPathPrefixes` constant -
  # used below only to check the module wires its own list onto the site, not
  # to independently re-derive what Bulwark actually needs (that is the module
  # comment's job, sourced from the real Bulwark docs).
  webmailPublicPathPrefixes = [
    "/webmail"
    "/.well-known/jmap"
    "/jmap"
    "/api/auth"
    "/auth"
  ];

  plan = tools.mailPlan { inherit lib; };

  camel =
    s:
    lib.concatMapStrings (w: lib.toUpper (builtins.substring 0 1 w) + builtins.substring 1 (-1) w) (
      lib.splitString "-" s
    );
  accountSecret = login: "mailAccount${camel login}";

  planAccounts = lib.mapAttrsToList (login: a: {
    inherit login;
    secretName = accountSecret login;
    aliases = a.aliases;
    sendAsAnyLocalAddress = a.sendAsAnyLocalAddress;
    admin = a.admin;
  }) cfg.accounts;

  # Recomputed from the same options mail.nix itself reads (cfg.bulwark.{version,hash}),
  # not echoed: `fetchurl` is a fixed-output derivation, so this is the same store path
  # mail.nix's own `bulwarkZip` resolves to whenever the hash option agrees - evaluating
  # it (unlike building it) never fetches anything, so this stays build-free here.
  webmailAppOf =
    c:
    if c.webmail == "bulwark" then
      {
        description = "Bulwark Webmail";
        resourceUrl = "file://${
          pkgs.fetchurl {
            url = "https://github.com/bulwarkmail/webmail/releases/download/${c.bulwark.version}/bulwark-lite-stalwart.zip";
            hash = c.bulwark.hash;
          }
        }";
        urlPrefix = "/webmail";
      }
    else
      null;
  webmailApp = webmailAppOf cfg;

  mainPlan = plan.mkMainPlan {
    domain = cfg.domain;
    accounts = planAccounts;
    inherit smtpPort submissionPort imapsPort;
    httpBind = "127.0.0.1:${toString httpPort}";
    certFile = "/var/lib/stalwart/tls/cert.pem";
    keyFile = "/var/lib/stalwart/tls/key.pem";
    dkimSelector = cfg.dkim.selector;
    dkimKeyFile = "/var/lib/stalwart/dkim/${cfg.dkim.selector}.key";
    relay =
      if cfg.relay == null then
        null
      else
        {
          inherit (cfg.relay) host port username;
          authSecretFile = "/run/stalwart/secrets/mailRelayPassword";
        };
    inherit (cfg) dnsServers;
  };
  # Its own plan, never folded into mainPlan - tools/mailPlan.nix's own comment on
  # mkWebmailPlan, and the module's comment on the call site, say why.
  webmailPlan = plan.mkWebmailPlan { inherit webmailApp; };
  # Slice F1: makes the main plan's own writes take live effect. A constant
  # (mkReloadPlan takes no arguments, unlike every other plan above), so
  # there is nothing for a host's own config to vary - the checks below are
  # about its *shape* against the other plans, not a value this module chose.
  reloadPlan = plan.mkReloadPlan;
  bootstrapPlan = plan.mkBootstrapPlan {
    hostName = cfg.hostName;
    domain = cfg.domain;
    pgSocketDir = "/run/postgresql";
    pgDatabase = "stalwart";
    pgUser = "stalwart";
    pgPoolMaxConnections = 8;
  };

  opOfType = t: lib.findFirst (op: op.object == t) null mainPlan;
  domainOp = opOfType "Domain";
  certOp = opOfType "Certificate";
  sysSettingsOp = opOfType "SystemSettings";
  listenerOp = opOfType "NetworkListener";
  authOp = opOfType "MtaStageAuth";
  rcptOp = opOfType "MtaStageRcpt";
  accountOp = opOfType "Account";
  dkimOp = opOfType "DkimSignature";
  tracerOp = opOfType "Tracer";
  routeOp = opOfType "MtaRoute";
  tlsStrategyOp = opOfType "MtaTlsStrategy";
  outboundOp = opOfType "MtaOutboundStrategy";
  dnsOp = opOfType "DnsResolver";
  appOp = lib.findFirst (op: op.object == "Application") null webmailPlan;
  actionOp = lib.findFirst (op: op.object == "Action") null webmailPlan;

  domainValue = lib.head (lib.attrValues domainOp.value);
  accountValues = accountOp.value;
  listenerValues = lib.attrValues listenerOp.value;
  bindsOf = l: lib.attrNames l.bind;

  # Every string anywhere in a plan (a list of ops), for "no literal secret"
  # checks - same shape as the 0.15.5 test's `collect`, over the new rendering.
  collect =
    v:
    if builtins.isString v then
      [ v ]
    else if builtins.isList v then
      lib.concatMap collect v
    else if builtins.isAttrs v then
      lib.concatMap collect (lib.attrValues v)
    else
      [ ];
  mainPlanStrings = collect mainPlan;
  bootstrapPlanStrings = collect bootstrapPlan;
  secretTokens = lib.filter (s: lib.hasPrefix "@@secret:" s) mainPlanStrings;

  credentialNames = map (c: lib.head (lib.splitString ":" c)) unitCfg.LoadCredential;
  credentialPath = c: lib.last (lib.splitString ":" c);
  mailSecretNames = lib.filter (lib.hasPrefix "mail") (lib.attrNames secrets.secrets);

  sendAsAny = lib.filterAttrs (_: a: a.sendAsAnyLocalAddress) cfg.accounts;
  adminLogins = lib.attrNames (lib.filterAttrs (_: a: a.admin) cfg.accounts);

  backendPort = lib.toInt (lib.last (lib.splitString ":" site.backend));
  backendAddr = lib.removePrefix "http://" (
    lib.concatStringsSep ":" (lib.init (lib.splitString ":" site.backend))
  );
  firewall = hestia.networking.firewall.allowedTCPPorts;
  withoutMail = extend [ { hosting.mail.enable = lib.mkForce false; } ];
  addedPorts = lib.filter (p: !(lib.elem p withoutMail.networking.firewall.allowedTCPPorts)) firewall;

  # A host that does have a relay, to check the outbound half.
  relayed = extend [
    {
      hosting.mail.relay = {
        host = "smtp.example.net";
        username = "relay-user";
      };
    }
  ];
  relayedCfg = relayed.hosting.mail;
  relayedPlan = plan.mkMainPlan {
    domain = relayedCfg.domain;
    accounts = lib.mapAttrsToList (login: a: {
      inherit login;
      secretName = accountSecret login;
      aliases = a.aliases;
      sendAsAnyLocalAddress = a.sendAsAnyLocalAddress;
      admin = a.admin;
    }) relayedCfg.accounts;
    inherit smtpPort submissionPort imapsPort;
    httpBind = "127.0.0.1:${toString httpPort}";
    certFile = "/var/lib/stalwart/tls/cert.pem";
    keyFile = "/var/lib/stalwart/tls/key.pem";
    dkimSelector = relayedCfg.dkim.selector;
    dkimKeyFile = "/var/lib/stalwart/dkim/${relayedCfg.dkim.selector}.key";
    relay = {
      inherit (relayedCfg.relay) host port username;
      authSecretFile = "/run/stalwart/secrets/mailRelayPassword";
    };
    inherit (relayedCfg) dnsServers;
  };
  relayedRouteOp = lib.findFirst (op: op.object == "MtaRoute") null relayedPlan;
  relayedOutboundOp = lib.findFirst (op: op.object == "MtaOutboundStrategy") null relayedPlan;
  relayedTlsOp = lib.findFirst (op: op.object == "MtaTlsStrategy") null relayedPlan;

  # Slice F1: a host that keeps dnsServers at its default ([ ], the system
  # resolver - what every VM test uses, hestia no longer does). Needed so this
  # file still proves the op is absent in that case, now that hestia's own
  # real configuration always has it present (see dnsOp/mainPlan above).
  noDnsCfg = (extend [ { hosting.mail.dnsServers = lib.mkForce [ ]; } ]).hosting.mail;
  noDnsPlan = plan.mkMainPlan {
    domain = noDnsCfg.domain;
    accounts = planAccounts;
    inherit smtpPort submissionPort imapsPort;
    httpBind = "127.0.0.1:${toString httpPort}";
    certFile = "/var/lib/stalwart/tls/cert.pem";
    keyFile = "/var/lib/stalwart/tls/key.pem";
    dkimSelector = noDnsCfg.dkim.selector;
    dkimKeyFile = "/var/lib/stalwart/dkim/${noDnsCfg.dkim.selector}.key";
    relay = null;
    inherit (noDnsCfg) dnsServers;
  };

  # A host with no relay but the owner has had the outbound port 25 limit
  # lifted: the warning has to disappear and nothing else may change. Kept
  # as its own `extend` (not just read off hestia) even though hestia itself
  # now matches this case (hosts/servers/hestia.nix, 2026-12-02): this is the
  # one that still exercises "setting it to true turns the warning off" as a
  # concrete module behaviour, independent of hestia's own current value.
  openPort25 = extend [ { hosting.mail.outbound25Open = true; } ];

  # The inverse: the owner has *not* had the limit lifted and there is still
  # no relay - the case hestia itself demonstrated until a22b3b5. Needed so
  # this file still proves the warning can actually fire, now that hestia's
  # own real configuration no longer does.
  limitNotLifted = extend [ { hosting.mail.outbound25Open = lib.mkForce false; } ];

  # The webmail-off case, for comparison against hestia's own real value
  # (hosts/servers/hestia.nix, 2026-12-02: "bulwark") - proves the allow-list
  # collapses back to "deny everything" exactly as it did before this slice
  # when no webmail is configured, rather than assuming it from reading the
  # module once.
  noWebmail = extend [ { hosting.mail.webmail = lib.mkForce null; } ];
  noWebmailSite = noWebmail.hosting.traefik.public.sites.mail;

  off = nixosConfigurations.iris.config;
in
# hestia: the module is on and the whole configuration's assertions hold
assert cfg.enable;
assert lib.all (a: a.assertion) hestia.assertions;
assert hestia.hosting.traefik.public.enable;
# the null relay is a warning, not an error: outgoing mail cannot work yet.
# The warning exists exactly when there is no relay and the owner has not
# confirmed the port 25 limit is lifted - a relationship, so a host that sets
# either half stops tripping it. hestia itself has had the limit lifted
# (hosts/servers/hestia.nix, 2026-12-02: a real 220 banner from Gmail on
# port 25), so the relationship now evaluates to "no warning" for hestia;
# `limitNotLifted` below is what still proves the warning can fire at all.
assert cfg.relay == null;
assert cfg.outbound25Open == true;
assert
  (lib.any (w: lib.hasInfix "hosting.mail.relay" w) hestia.warnings)
  == (cfg.relay == null && !cfg.outbound25Open);
assert !(lib.any (w: lib.hasInfix "hosting.mail.relay" w) openPort25.warnings);
assert openPort25.hosting.mail.relay == null;
assert lib.any (w: lib.hasInfix "hosting.mail.relay" w) limitNotLifted.warnings;
assert limitNotLifted.hosting.mail.relay == null;

# the firewall: exactly the module's own public services are added, and the
# loopback management backend is never one of them
assert lib.length addedPorts == 3;
assert lib.all (p: lib.elem p firewall) addedPorts;
assert !(lib.elem backendPort addedPorts);

# every account's primary address is still exactly "<login>@<domain>" - the
# module's own assertion (forced by 1.x: Account.emailAddress is read-only)
# re-checked here as a relationship, not a value echo
assert lib.all (login: cfg.accounts.${login}.address == "${login}@${cfg.domain}") (
  lib.attrNames cfg.accounts
);
assert
  lib.attrNames cfg.accounts == [
    "bounce"
    "catchall"
    "noreply"
    "odoo"
    "thijs"
  ];

# the public site: it points at the loopback HTTP backend and carries the mail
# host's name. hestia has a webmail configured (2026-12-02), so the site is now
# an allow-list of exactly the paths Bulwark needs - not "deny / with holes" -
# and the webmail-off case (noWebmail) is what still proves "serves nothing to
# the internet" as a concrete module behaviour, independent of hestia's own
# current value.
assert site.host == cfg.hostName;
assert site.backend == "http://127.0.0.1:${toString backendPort}";
assert cfg.webmail == "bulwark";
assert sorted site.allowPathPrefixes == sorted webmailPublicPathPrefixes;
assert site.denyPathPrefixes == [ ];
assert site.probePaths == [ "/webmail/" ];
assert site.responseHeaders."X-Content-Type-Options" == "nosniff";
assert lib.hasInfix "frame-ancestors" site.responseHeaders."Content-Security-Policy";
# never a wholesale script-src/default-src here: Bulwark's own entry document
# carries its own CSP meta tag already (module comment), and a header that also
# restricted script-src could collide with it.
assert !(lib.hasInfix "script-src" site.responseHeaders."Content-Security-Policy");

assert noWebmailSite.allowPathPrefixes == [ ];
assert lib.any (d: lib.hasPrefix d "/") noWebmailSite.denyPathPrefixes;
assert noWebmailSite.probePaths == [ ];
assert noWebmailSite.responseHeaders == { };

# the Application + Action/UpdateApps ops: present and correct when a webmail is
# configured, absent entirely (not half-written) otherwise - mirrored from the
# same cfg.bulwark.{version,hash} options mail.nix itself reads, via the same
# fixed-output fetchurl call (webmailAppOf above), not echoed.
assert webmailApp != null;
assert appOp != null;
assert actionOp != null;
assert appOp."@type" == "upsert";
assert appOp.matchOn == [ "urlPrefix" ];
assert (lib.head (lib.attrValues appOp.value)).description == webmailApp.description;
assert (lib.head (lib.attrValues appOp.value)).resourceUrl == webmailApp.resourceUrl;
assert lib.hasPrefix "file:///nix/store/" webmailApp.resourceUrl;
assert (lib.head (lib.attrValues appOp.value)).urlPrefix == { "/webmail" = true; };
assert actionOp."@type" == "create";
assert (lib.head (lib.attrValues actionOp.value))."@type" == "UpdateApps";
assert webmailAppOf noWebmail.hosting.mail == null;

# the reload plan (slice F1): exactly one op, the same operation discipline
# (a `create` of an `Action`) as the webmail plan's own UpdateApps op above -
# but a distinct action, never the same one
assert lib.length reloadPlan == 1;
assert (lib.head reloadPlan).object == actionOp.object;
assert (lib.head reloadPlan)."@type" == actionOp."@type";
assert (lib.head (lib.attrValues (lib.head reloadPlan).value))."@type" == "ReloadSettings";
assert
  (lib.head (lib.attrValues (lib.head reloadPlan).value))."@type"
  != (lib.head (lib.attrValues actionOp.value))."@type";

# secrets: every credential the unit loads is an opnix item of the Homelab
# vault, root-owned, mode 0400, and readable only by this unit; no credential
# is unused and no opnix item is a stray
assert sorted credentialNames == sorted mailSecretNames;
assert lib.all (
  c: credentialPath c == secrets.secretPaths.${lib.head (lib.splitString ":" c)}
) unitCfg.LoadCredential;
assert lib.all (n: lib.hasPrefix "op://Homelab/" secrets.secrets.${n}.reference) mailSecretNames;
assert lib.all (
  n: secrets.secrets.${n}.owner == "root" && secrets.secrets.${n}.mode == "0400"
) mailSecretNames;
assert lib.all (
  n: lib.all (s: hestia.systemd.services ? ${s}) secrets.secrets.${n}.services
) mailSecretNames;
# an opnix item exists for every account, the admin and (when configured) the relay
assert
  sorted mailSecretNames
  == sorted ([ "mailAdminPassword" ] ++ (map accountSecret (lib.attrNames cfg.accounts)));

# no secret value anywhere in either rendered plan - only @@secret:...@@
# tokens, resolved at runtime by the unit's prepare script, never by Nix
assert !(lib.any (s: lib.hasInfix "op://" s) (mainPlanStrings ++ bootstrapPlanStrings));
assert !(lib.any (s: lib.hasInfix secrets.outputDir s) (mainPlanStrings ++ bootstrapPlanStrings));
assert secretTokens != [ ];
assert
  sorted (lib.unique secretTokens)
  == sorted (map (login: "@@secret:${accountSecret login}@@") (lib.attrNames cfg.accounts));
# every account's credential carries exactly its own token, once
assert lib.all (
  login: accountValues."acct-${login}".credentials."0".secret == "@@secret:${accountSecret login}@@"
) (lib.attrNames cfg.accounts);

# the accounts: Internal directory, matched on [name, domainId], and the
# web-interface role is set for exactly the accounts marked admin - and only
# those
assert accountOp."@type" == "upsert";
assert
  accountOp.matchOn == [
    "name"
    "domainId"
  ];
assert lib.attrNames accountValues == map (login: "acct-${login}") (lib.attrNames cfg.accounts);
assert lib.all (login: accountValues."acct-${login}".name == login) (lib.attrNames cfg.accounts);
assert lib.all (login: accountValues."acct-${login}".domainId == "#domain-main") (
  lib.attrNames cfg.accounts
);
assert lib.all (
  login: (accountValues."acct-${login}".roles or null) == { "@type" = "Admin"; }
) adminLogins;
assert lib.all (login: !(accountValues."acct-${login}" ? roles)) (
  lib.subtractLists adminLogins (lib.attrNames cfg.accounts)
);
assert adminLogins == [ "thijs" ];

# must-match-sender: only the sendAsAnyLocalAddress accounts are exempt, and
# the default left behind is the strict one
assert lib.attrNames sendAsAny == [ "odoo" ];
assert lib.any (c: lib.hasInfix "authenticated_as == 'odoo'" (c."if" or "")) (
  lib.attrValues authOp.value.mustMatchSender.match
);
assert authOp.value.mustMatchSender."else" == "true";
assert authOp.value.require."else" == "local_port != ${toString smtpPort}";
# relaying: only a signed-in session may send to another domain (no open relay on 25),
# and a constant false would also refuse every authenticated mail to a customer
assert rcptOp.value.allowRelaying."else" == "false";
assert lib.any (c: c."if" == "!is_empty(authenticated_as)" && c."then" == "true") (
  lib.attrValues rcptOp.value.allowRelaying.match
);

# no domain-wide catch-all (owner decision Q19): the field is simply absent,
# not set to null
assert !(domainValue ? catchAllAddress);
assert domainValue.name == cfg.domain;
assert domainValue.enable;

# the certificate: matched on its own File pointer (so a renewal, which only
# changes the bytes behind the same path, never churns the object), and
# SystemSettings names it as the default for clients that send no SNI
assert certOp."@type" == "reconcile";
assert certOp.matchOn == [ "certificate" ];
assert sysSettingsOp.value.defaultCertificateId == "#cert-main";

# the listeners: reconciled (the whole set, as insert_safe_defaults' own
# defaults have to be replaced), and the public ones carry useTls/implicitTls
# the way the submission/IMAPS policy needs - no plaintext submission
assert listenerOp."@type" == "reconcile";
assert lib.length listenerValues == 4;
assert lib.all (l: l ? name) listenerValues;
assert
  sorted (map (l: l.name) listenerValues) == [
    "http"
    "imaps"
    "smtp"
    "submission"
  ];
assert (lib.findFirst (l: l.name == "submission") null listenerValues).useTls;
assert !(lib.findFirst (l: l.name == "submission") null listenerValues).implicitTls;
assert (lib.findFirst (l: l.name == "imaps") null listenerValues).implicitTls;
assert !(lib.findFirst (l: l.name == "smtp") null listenerValues).useTls;
assert !(lib.findFirst (l: l.name == "http") null listenerValues).useTls;

# DKIM: one signature, upserted (not reconciled, so a hand-created second one
# is left alone), on the domain just upserted above, with the configured
# selector and a key file under the state directory
assert dkimOp."@type" == "upsert";
assert
  dkimOp.matchOn == [
    "domainId"
    "selector"
  ];
assert (lib.head (lib.attrValues dkimOp.value))."@type" == "Dkim1RsaSha256";
assert (lib.head (lib.attrValues dkimOp.value)).domainId == "#domain-main";
assert (lib.head (lib.attrValues dkimOp.value)).selector == cfg.dkim.selector;
assert lib.hasPrefix "/var/lib/stalwart/dkim/"
  (lib.head (lib.attrValues dkimOp.value)).privateKey.filePath;

# the tracer: journal (for journalctl -p err) and stdout at warn (because
# journald drops every keyed detail of a Stalwart event) - the server's own
# default otherwise logs to a file, never the journal at all
assert tracerOp."@type" == "reconcile";
assert
  sorted (map (t: t."@type") (lib.attrValues tracerOp.value)) == [
    "Journal"
    "Stdout"
  ];
assert
  (lib.findFirst (t: t."@type" == "Stdout") null (lib.attrValues tracerOp.value)).level == "warn";

# with a relay, everything outbound goes through it, with STARTTLS required
# and the password kept out of the store (a File pointer, not a token)
assert relayedRouteOp."@type" == "upsert";
assert (lib.head (lib.attrValues relayedRouteOp.value))."@type" == "Relay";
assert (lib.head (lib.attrValues relayedRouteOp.value)).host == relayedCfg.relay.host;
assert !(lib.head (lib.attrValues relayedRouteOp.value)).implicitTls;
assert (lib.head (lib.attrValues relayedRouteOp.value)).authSecret."@type" == "File";
assert !(lib.any (s: lib.hasInfix "op://" s) (collect relayedPlan));
assert relayedTlsOp.value."tls-relay".startTls == "Required";
assert relayedOutboundOp.value.tls."else" == "'relay'";
assert lib.any (c: (c."then" or "") == "'local'") (
  lib.attrValues relayedOutboundOp.value.route.match
);
assert relayedOutboundOp.value.route."else" == "'relay'";
assert !(lib.any (w: lib.hasInfix "hosting.mail.relay" w) relayed.warnings);
# and without one, none of the relay objects exist at all, so nothing is
# silently half-configured
assert opOfType "MtaRoute" == null;
assert opOfType "MtaTlsStrategy" == null;
assert opOfType "MtaOutboundStrategy" == null;

# the DNS resolver (slice F1): hestia's own configuration sets it (not the
# default), the op exists exactly when the option is non-empty, and its
# server count tracks the option's length rather than a literal
assert cfg.dnsServers != [ ];
assert dnsOp != null;
assert dnsOp."@type" == "update";
assert dnsOp.value."@type" == "Custom";
assert lib.length (lib.attrNames dnsOp.value.servers) == lib.length cfg.dnsServers;
assert lib.all (s: s.protocol == "udp" && s.port == 53) (lib.attrValues dnsOp.value.servers);
assert lib.findFirst (op: op.object == "DnsResolver") null noDnsPlan == null;

# the bootstrap plan: PostgreSQL over the unix socket (peer auth - no
# password field at all), the Internal directory, and the pool limit held
# against Odoo's and PostgreSQL's own
assert (lib.head bootstrapPlan).value.dataStore."@type" == "PostgreSql";
assert lib.hasPrefix "/" (lib.head bootstrapPlan).value.dataStore.host;
assert !((lib.head bootstrapPlan).value.dataStore ? authSecret);
assert (lib.head bootstrapPlan).value.directory."@type" == "Internal";
assert (lib.head bootstrapPlan).value.dataStore.database == "stalwart";
assert lib.elem (lib.head bootstrapPlan).value.dataStore.database pg.ensureDatabases;
assert lib.any (
  u: u.name == (lib.head bootstrapPlan).value.dataStore.database && u.ensureDBOwnership
) pg.ensureUsers;
assert
  (lib.head bootstrapPlan).value.dataStore.poolMaxConnections
  + odoo.db_maxconn * (hestia.hosting.odoo.workers + 2) <= pg.settings.max_connections;

# memory and the OOM killer: the mail server is throttled rather than killed,
# and the kernel reaches for Odoo first and for the database last
assert unitCfg.MemoryHigh == cfg.memoryHigh;
assert !(unitCfg ? MemoryMax);
assert hestia.systemd.services.postgresql.serviceConfig.OOMScoreAdjust < unitCfg.OOMScoreAdjust;
assert unitCfg.OOMScoreAdjust < hestia.systemd.services.odoo.serviceConfig.OOMScoreAdjust;

# the unit: waits for the database everything lives in, prepares its secrets
# before Stalwart reads them, restarts on failure (the bootstrap-mode race's
# actual fix - see the module header) and is bounded so a permanently broken
# plan does not restart forever
assert lib.elem "postgresql.target" unit.after;
assert lib.elem "postgresql.target" unit.requires;
assert lib.elem "stalwart-tls.service" unit.wants;
assert unitCfg.Restart == "on-failure";
assert unitCfg.StateDirectory == "stalwart";
assert unitCfg.RuntimeDirectory == "stalwart";
assert lib.hasInfix "stalwart-prepare" unitCfg.ExecStartPre;
assert lib.hasInfix "stalwart-apply" unitCfg.ExecStartPost;
assert lib.all (u: hestia.systemd.units.${u}.text != "") [
  "stalwart.service"
  "stalwart-tls.service"
  "stalwart-tls.path"
];

# the certificate export: runs after Traefik, watches its ACME store, and the
# path unit names exactly that store
assert lib.elem "traefik.service" tlsUnit.after;
assert
  hestia.systemd.paths.stalwart-tls.pathConfig.PathChanged
  == hestia.hosting.traefik.public.acme.storage;
assert hestia.systemd.paths.stalwart-tls.pathConfig.Unit == "stalwart-tls.service";
assert lib.elem "multi-user.target" hestia.systemd.paths.stalwart-tls.wantedBy;

# a server that does not enable it gets nothing: no units, no ports, no
# secrets, no accounts
assert !off.hosting.mail.enable;
assert !(off.systemd.services ? stalwart);
assert !(off.systemd.services ? stalwart-tls);
assert !(off.systemd.paths ? stalwart-tls);
assert off.hosting.mail.accounts == { };
assert !(off.hosting.traefik.public.sites ? mail);
assert lib.all (p: !(lib.elem p (off.networking.firewall.allowedTCPPorts or [ ]))) addedPorts;
assert !(lib.any (lib.hasPrefix "mail") (lib.attrNames off.services.onepassword-secrets.secrets));

# mail without the public entrypoints does not evaluate (there would be no way
# to get the certificate), and neither does asking for the webmail that is not
# implemented, or an account whose address disagrees with <login>@<domain>
assert
  !(ok
    (extend [ { hosting.traefik.public.enable = lib.mkForce false; } ]).system.build.toplevel.drvPath
  );
assert !(ok (extend [ { hosting.mail.webmail = "roundcube"; } ]).system.build.toplevel.drvPath);
assert
  !(ok
    (extend [
      { hosting.mail.accounts.extra.address = "someone-else@elsewhere.test"; }
    ]).system.build.toplevel.drvPath
  );
# and so is a login that cannot become a camelCase opnix name
assert !(ok (extend [ { hosting.mail.accounts."Odoo_2" = { }; } ]).system.build.toplevel.drvPath);

pkgs.runCommand "hestia-mail" { } "touch $out"
