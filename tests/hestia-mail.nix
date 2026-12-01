# Evaluation check of the mail module (modules/server/hosting/mail.nix) on
# hestia, which enables it, and of a server that does not (iris). As in
# tests/hestia-odoo.nix the asserts are relationships between the things the
# module wires together rather than a second copy of the values, so a changed
# port, domain or account name still has to be consistent everywhere.
#
# What it proves: the firewall opens exactly the ports Stalwart binds on an
# address other than loopback and none of the ones it binds on loopback; the
# ports it opens are the ones this module added and nothing else; no secret
# value is anywhere in the configuration Stalwart is given (every password is a
# `%{file:...}%` macro of a file the unit's pre-start script writes from a
# systemd credential, and every credential has an opnix item); the public
# Traefik site points at the loopback HTTP listener and refuses every path to
# everyone but the node; one PostgreSQL store serves all of Stalwart's storage
# and the database and role it names are the ones PostgreSQL is told to create,
# over a unix socket (so there is no database password at all); Stalwart,
# PostgreSQL and Odoo together cannot ask for more connections than PostgreSQL
# allows; the OOM killer reaches for Odoo before the mail server and for the
# mail server before the database; the DKIM signature is named the way
# Stalwart's own signing expression builds the name; no mailbox claims the
# domain-wide wildcard address (Odoo's default addressing has no catch-all);
# the "Hetzner blocks port 25" warning exists exactly when there is no relay
# and the owner has not confirmed the limit is lifted; a relay, when there is
# one, requires STARTTLS and keeps its password out of the store; and
# dropping the public ingress, or asking for the webmail that does not exist
# yet, fails the evaluation. On iris: no units, no ports, no secrets, no
# accounts.
#
# The asserts run at evaluation: `nix eval .#checks.x86_64-linux.hestia-mail.drvPath`.
# It deliberately does not `builtins.readFile` the rendered configuration: a
# generated store path read at evaluation is import-from-derivation, which is
# what makes the pre-existing `monitoring` check fail under `nix flake check`.
{
  pkgs,
  lib,
  nixosConfigurations,
}:
let
  host = nixosConfigurations.hestia;
  hestia = host.config;
  cfg = hestia.hosting.mail;
  stalwart = hestia.services.stalwart;
  set = stalwart.settings;
  unit = hestia.systemd.services.stalwart;
  site = hestia.hosting.traefik.public.sites.mail;
  secrets = hestia.services.onepassword-secrets;
  pg = hestia.services.postgresql;
  odoo = hestia.services.odoo.settings.options;

  ok = v: (builtins.tryEval (builtins.deepSeq v v)).success;
  extend = modules: (host.extendModules { inherit modules; }).config;
  sorted = lib.sort (a: b: a < b);

  # Every listener Stalwart binds, as { addr; port; }.
  binds = lib.concatMap (
    l:
    map (b: {
      addr = lib.concatStringsSep ":" (lib.init (lib.splitString ":" b));
      port = lib.toInt (lib.last (lib.splitString ":" b));
    }) l.bind
  ) (lib.attrValues set.server.listener);
  isLoopback = b: lib.hasPrefix "127." b.addr || b.addr == "[::1]";
  publicPorts = map (b: b.port) (lib.filter (b: !(isLoopback b)) binds);
  loopbackPorts = map (b: b.port) (lib.filter isLoopback binds);
  firewall = hestia.networking.firewall.allowedTCPPorts;
  # What this module, and nothing else on the host, opened.
  withoutMail = extend [ { hosting.mail.enable = lib.mkForce false; } ];
  addedPorts = lib.filter (p: !(lib.elem p withoutMail.networking.firewall.allowedTCPPorts)) firewall;

  # Every string anywhere in the configuration Stalwart is handed.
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
  settingStrings = collect set;
  macros = lib.filter (s: lib.hasPrefix "%{file:" s) settingStrings;
  macroPath = s: lib.removeSuffix "}%" (lib.removePrefix "%{file:" s);

  credentialNames = map (c: lib.head (lib.splitString ":" c)) unit.serviceConfig.LoadCredential;
  credentialPath = c: lib.last (lib.splitString ":" c);
  mailSecretNames = lib.filter (lib.hasPrefix "mail") (lib.attrNames secrets.secrets);
  secretsDir = "/run/stalwart/secrets/";
  credentialOf = s: lib.removePrefix secretsDir (macroPath s);

  # Where the public site sends what it does not refuse.
  backendPort = lib.toInt (lib.last (lib.splitString ":" site.backend));
  backendAddr = lib.removePrefix "http://" (
    lib.concatStringsSep ":" (lib.init (lib.splitString ":" site.backend))
  );

  principals = set.directory.${set.storage.directory}.principals;
  accountMacros = map (login: lib.head principals.${login}.secret) (lib.attrNames cfg.accounts);
  sendAsAny = lib.filterAttrs (_: a: a.sendAsAnyLocalAddress) cfg.accounts;
  stores = set.store;
  storageSelectors = [
    set.storage.data
    set.storage.blob
    set.storage.fts
    set.storage.lookup
  ];

  # A host that does have a relay, to check the outbound half.
  relayed = extend [
    {
      hosting.mail.relay = {
        host = "smtp.example.net";
        username = "relay-user";
      };
    }
  ];
  relaySet = relayed.services.stalwart.settings;

  # A host with no relay but the owner has had the outbound port 25 limit
  # lifted: the warning has to disappear and nothing else may change.
  openPort25 = extend [ { hosting.mail.outbound25Open = true; } ];

  off = nixosConfigurations.iris.config;
in
# hestia: the module is on and the whole configuration's assertions hold
assert cfg.enable;
assert stalwart.enable;
assert lib.all (a: a.assertion) hestia.assertions;
assert hestia.hosting.traefik.public.enable;
# the null relay is a warning, not an error: outgoing mail cannot work yet.
# The warning exists exactly when there is no relay and the owner has not
# confirmed the port 25 limit is lifted - a relationship, so a host that sets
# either half stops tripping it.
assert cfg.relay == null;
assert cfg.outbound25Open == false;
assert
  (lib.any (w: lib.hasInfix "hosting.mail.relay" w) hestia.warnings)
  == (cfg.relay == null && !cfg.outbound25Open);
# outbound25Open silences the warning and changes nothing else Stalwart is given
assert !(lib.any (w: lib.hasInfix "hosting.mail.relay" w) openPort25.warnings);
assert openPort25.hosting.mail.relay == null;
assert openPort25.services.stalwart.settings == set;

# the firewall and the listeners agree, in both directions
assert publicPorts != [ ];
assert lib.all (p: lib.elem p firewall) publicPorts;
assert lib.all (p: !(lib.elem p firewall)) loopbackPorts;
assert sorted addedPorts == sorted publicPorts;
# the management interface is bound, and only where the machine itself can see it
assert loopbackPorts != [ ];

# no secret value in anything the module renders into the store: the passwords
# are macros, and every macro names either a credential this unit is given or a
# file one of these units writes into the state directory
assert !(lib.any (s: lib.hasInfix "op://" s) settingStrings);
assert !(lib.any (s: lib.hasInfix secrets.outputDir s) settingStrings);
assert macros != [ ];
assert lib.all (
  s: lib.elem (credentialOf s) credentialNames || lib.hasPrefix "/var/lib/stalwart/" (macroPath s)
) macros;
# every account reads one password of its own, from a credential nothing else
# reads, and every credential is an opnix item of the Homelab vault
assert lib.all (login: lib.length principals.${login}.secret == 1) (lib.attrNames cfg.accounts);
assert lib.all (s: lib.elem (credentialOf s) credentialNames) accountMacros;
assert lib.length (lib.unique accountMacros) == lib.length accountMacros;
assert !(lib.elem set.authentication.fallback-admin.secret accountMacros);
assert sorted credentialNames == sorted mailSecretNames;
assert lib.all (
  c: credentialPath c == secrets.secretPaths.${lib.head (lib.splitString ":" c)}
) unit.serviceConfig.LoadCredential;
assert lib.all (n: lib.hasPrefix "op://Homelab/" secrets.secrets.${n}.reference) mailSecretNames;
assert lib.all (
  n: secrets.secrets.${n}.owner == "root" && secrets.secrets.${n}.mode == "0400"
) mailSecretNames;
assert lib.all (
  n: lib.all (s: hestia.systemd.services ? ${s}) secrets.secrets.${n}.services
) mailSecretNames;
# every credential is read by exactly one macro, so none is dead and none is shared
assert lib.all (n: lib.length (lib.filter (s: credentialOf s == n) macros) == 1) credentialNames;
# the fallback administrator has a password, and it is not a literal
assert lib.hasPrefix "%{file:" set.authentication.fallback-admin.secret;
assert set.authentication.fallback-admin.user != "";

# the accounts: no principal claims a wildcard address. Odoo's default
# addressing has no domain-wide catch-all, so an address nothing claims falls
# through Stalwart's own catch-all lookup (which retries "@<domain>") to no
# match at all, and the module must not need to configure a wildcard anywhere
# to get that.
assert lib.attrNames principals == lib.attrNames cfg.accounts;
assert lib.all (login: !(lib.any (e: lib.hasPrefix "@" e) principals.${login}.email)) (
  lib.attrNames cfg.accounts
);
assert lib.all (login: lib.head principals.${login}.email == cfg.accounts.${login}.address) (
  lib.attrNames cfg.accounts
);
assert lib.all (login: principals.${login}.name == login) (lib.attrNames cfg.accounts);
# nobody but the submission account may use an envelope sender it does not own,
# and the default the module leaves behind is the strict one
assert lib.attrNames sendAsAny == [ "odoo" ];
assert lib.all (
  login:
  lib.any (
    c: lib.hasInfix "authenticated_as == '${login}'" (c."if" or "")
  ) set.session.auth.must-match-sender
) (lib.attrNames sendAsAny);
assert lib.any (c: (c."else" or "") == "true") set.session.auth.must-match-sender;

# the public site: it points at the loopback HTTP listener, carries the mail
# host's name and serves nothing to the internet
assert site.host == cfg.hostName;
assert site.host == set.server.hostname;
# the backend is an address and port Stalwart really binds, and that bind is one
# of the loopback ones, so the site is the only way in from anywhere else
assert lib.any (b: b.addr == backendAddr && b.port == backendPort) binds;
assert lib.all (b: isLoopback b) (
  lib.filter (b: b.addr == backendAddr && b.port == backendPort) binds
);
assert !(lib.elem backendPort publicPorts);
assert lib.any (d: lib.hasPrefix d "/api/settings/list") site.denyPathPrefixes;
assert lib.any (d: lib.hasPrefix d "/") site.denyPathPrefixes;
assert site.probePaths == [ ];
assert site.pathPrefixes == { };

# one store for everything, in the PostgreSQL this host is told to create, over
# the unix socket (peer authentication, hence no password anywhere)
assert lib.attrNames stores == [ "db" ];
assert stores.db.type == "postgresql";
assert lib.all (s: s == "db") storageSelectors;
assert lib.all (s: stores ? ${s}) storageSelectors;
assert set.directory ? ${set.storage.directory};
assert set.directory.${set.storage.directory}.type == "memory";
assert lib.hasPrefix "/" stores.db.host;
assert !(stores.db ? password);
assert !(stores.db ? path);
assert lib.elem stores.db.database pg.ensureDatabases;
assert lib.any (u: u.name == stores.db.user && u.ensureDBOwnership) pg.ensureUsers;
assert stores.db.database == stores.db.user;
assert stores.db.user == stalwart.user;
# every connection Stalwart, Odoo and its workers may open fits in PostgreSQL
assert
  stores.db.pool.max-connections + odoo.db_maxconn * (hestia.hosting.odoo.workers + 2)
  <= pg.settings.max_connections;

# memory and the OOM killer: the mail server is throttled rather than killed,
# and the kernel reaches for Odoo first and for the database last
assert unit.serviceConfig.MemoryHigh == cfg.memoryHigh;
assert !(unit.serviceConfig ? MemoryMax);
assert
  hestia.systemd.services.postgresql.serviceConfig.OOMScoreAdjust < unit.serviceConfig.OOMScoreAdjust;
assert
  unit.serviceConfig.OOMScoreAdjust < hestia.systemd.services.odoo.serviceConfig.OOMScoreAdjust;

# the unit: it waits for the database it keeps everything in, prepares its
# secrets before Stalwart reads them, and gets a tmpfs to put them in. The
# rendered text comes first, because that is what forces every definition this
# module adds to the units to merge with the ones nixpkgs' module already made
# (a conflicting serviceConfig key is invisible to an assert that reads one
# attribute at a time).
assert lib.all (u: hestia.systemd.units.${u}.text != "") [
  "stalwart.service"
  "stalwart-tls.service"
  "stalwart-tls.path"
];
assert lib.elem "postgresql.target" unit.after;
assert lib.elem "postgresql.target" unit.requires;
assert lib.any (e: lib.hasInfix "stalwart-prepare" e) unit.serviceConfig.ExecStartPre;
assert unit.serviceConfig.RuntimeDirectory == "stalwart";
assert unit.serviceConfig.RuntimeDirectoryMode == "0700";
# the certificate comes from Traefik, so the export runs at boot and whenever
# Traefik rewrites its ACME store
assert lib.elem "stalwart-tls.service" unit.wants;
assert hestia.systemd.services ? stalwart-tls;
assert
  hestia.systemd.paths.stalwart-tls.pathConfig.PathChanged
  == hestia.hosting.traefik.public.acme.storage;
assert hestia.systemd.paths.stalwart-tls.pathConfig.Unit == "stalwart-tls.service";
assert lib.elem "multi-user.target" hestia.systemd.paths.stalwart-tls.wantedBy;
# and the certificate the configuration names is the pair that unit writes
assert lib.hasPrefix "%{file:" set.certificate.default.cert;
assert lib.hasPrefix "%{file:" set.certificate.default.private-key;
assert lib.all (s: lib.hasPrefix "/var/lib/stalwart/tls/" (macroPath s)) [
  set.certificate.default.cert
  set.certificate.default.private-key
];

# DKIM: one signature, named the way Stalwart's own default signing expression
# builds the name for this domain (`'rsa-' + sender_domain`), with its key read
# from the file the pre-start script generates
assert lib.attrNames set.signature == [ "rsa-${cfg.domain}" ];
assert set.signature."rsa-${cfg.domain}".domain == cfg.domain;
assert set.signature."rsa-${cfg.domain}".algorithm == "rsa-sha256";
assert set.signature."rsa-${cfg.domain}".selector == cfg.dkim.selector;
assert
  macroPath set.signature."rsa-${cfg.domain}".private-key
  == "/var/lib/stalwart/dkim/${cfg.dkim.selector}.key";
# bounces and reports come from the mail domain, and the host is inside it
assert set.report.domain == cfg.domain;
assert lib.hasSuffix ".${cfg.domain}" cfg.hostName;

# with a relay, everything outbound goes through it, with STARTTLS required and
# the password still outside the store
assert relaySet.queue.route.relay.type == "relay";
assert relaySet.queue.route.relay.address == relayed.hosting.mail.relay.host;
assert relaySet.queue.route.relay.port == relayed.hosting.mail.relay.port;
assert relaySet.queue.route.relay.port != 25;
assert !relaySet.queue.route.relay.tls.implicit;
assert lib.hasPrefix "%{file:" relaySet.queue.route.relay.auth.secret;
assert !(lib.any (s: lib.hasInfix "op://" s) (collect relaySet));
assert relaySet.queue.tls.relay.starttls == "require";
assert relaySet.queue.strategy.tls == "'relay'";
assert lib.any (c: (c."else" or "") == "'relay'") relaySet.queue.strategy.route;
assert lib.any (c: (c."then" or "") == "'local'") relaySet.queue.strategy.route;
assert !(lib.any (w: lib.hasInfix "hosting.mail.relay" w) relayed.warnings);
# and without one there is no route at all, so nothing silently half-configured
assert !(set ? queue);

# a server that does not enable it gets nothing: no units, no ports, no secrets
assert !off.services.stalwart.enable;
assert !(off.systemd.services ? stalwart);
assert !(off.systemd.services ? stalwart-tls);
assert !(off.systemd.paths ? stalwart-tls);
assert off.hosting.mail.accounts == { };
assert !(off.hosting.traefik.public.sites ? mail);
assert lib.all (p: !(lib.elem p (off.networking.firewall.allowedTCPPorts or [ ]))) publicPorts;
assert !(lib.any (lib.hasPrefix "mail") (lib.attrNames off.services.onepassword-secrets.secrets));

# mail without the public entrypoints does not evaluate (there would be no way
# to get the certificate), and neither does asking for the webmail that is not
# implemented
assert
  !(ok
    (extend [ { hosting.traefik.public.enable = lib.mkForce false; } ]).system.build.toplevel.drvPath
  );
assert !(ok (extend [ { hosting.mail.webmail = "roundcube"; } ]).system.build.toplevel.drvPath);
# catchAll no longer exists as an option: setting it is a type error, which is
# the strongest proof the module cannot be made to create a wildcard account
assert
  !(ok (extend [ { hosting.mail.accounts.extra.catchAll = true; } ]).system.build.toplevel.drvPath);
# and so is a login that cannot become a camelCase opnix name
assert !(ok (extend [ { hosting.mail.accounts."Odoo_2" = { }; } ]).system.build.toplevel.drvPath);

pkgs.runCommand "hestia-mail" { } "touch $out"
