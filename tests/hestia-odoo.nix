# Evaluation check of the Odoo module (modules/server/hosting/odoo.nix,
# odoo/addons.nix and odoo/oteny.nix) on hestia, which enables it, and of a
# server that does not (iris): the asserts are relationships between the
# things the module wires together, not a second copy of the values, so a
# changed port or database name still has to be consistent.
#
# What it proves: the Traefik site points at the addresses and ports Odoo binds, the
# websocket goes to the gevent worker, the denied paths do not swallow the probe
# path, the Kanidm client's callback is on the public host, the admin password is
# nowhere in the generated configuration (only in the credential the wrapper reads),
# the addons Odoo is given are the ones in `addons_path` and unquoted (nixpkgs'
# module quotes them, which Odoo 19 silently skips), the six Oteny community
# modules are exactly the ones named in the plan, each at the same pinned commit
# and each manifest's version for Odoo 19, the database filter matches the
# one database and nothing else, PostgreSQL can serve every connection Odoo may open
# and is the one the OOM killer spares, and dropping the public ingress out from
# under Odoo fails the evaluation. On iris: no units, no ports, no secrets.
#
# The asserts run at evaluation: `nix eval .#checks.x86_64-linux.hestia-odoo.drvPath`.
{
  pkgs,
  lib,
  nixosConfigurations,
}:
let
  host = nixosConfigurations.hestia;
  hestia = host.config;
  cfg = hestia.hosting.odoo;
  odoo = hestia.services.odoo;
  opt = odoo.settings.options;
  unit = hestia.systemd.services.odoo;
  site = hestia.hosting.traefik.public.sites.odoo;
  access = hestia.homelab.access.odoo;
  secrets = hestia.services.onepassword-secrets;
  pg = hestia.services.postgresql;

  # Every backend the public site sends traffic to.
  backends = [ site.backend ] ++ lib.attrValues site.pathPrefixes;

  off = nixosConfigurations.iris.config;
  offPorts = off.networking.firewall.allowedTCPPorts or [ ];

  ok = v: (builtins.tryEval (builtins.deepSeq v v)).success;
  # Odoo only listens on loopback, so without the public entrypoints the site is
  # unreachable; the module asserts on it and the assert has to bite.
  withoutPublic =
    (host.extendModules {
      modules = [ { hosting.traefik.public.enable = lib.mkForce false; } ];
    }).config.system.build.toplevel.drvPath;
in
# hestia: the module is on, and every assertion of the configuration holds
assert cfg.enable;
assert odoo.enable;
assert lib.all (a: a.assertion) hestia.assertions;
assert hestia.hosting.traefik.public.enable;

# the public site and Odoo agree on where Odoo is
assert site.host == cfg.host;
assert site.backend == "http://${opt.http_interface}:${toString opt.http_port}";
assert site.pathPrefixes."/websocket" == "http://${opt.http_interface}:${toString opt.gevent_port}";
assert opt.http_port != opt.gevent_port;
# nothing is sent anywhere but the address Odoo binds
assert lib.all (u: lib.hasInfix "//${opt.http_interface}:" u) backends;
assert opt.http_interface == "127.0.0.1";
# behind a proxy, Odoo has to be told to read the forwarded headers
assert opt.proxy_mode;
# a path the monitor probes must not be one of the paths this host refuses to serve
assert lib.all (p: !(lib.any (d: lib.hasPrefix d p) site.denyPathPrefixes)) site.probePaths;
assert site.probePaths != [ ];
# the database manager: off in Odoo, and refused at the front door as well
assert !opt.list_db;
assert lib.any (d: lib.hasPrefix d "/web/database/manager") site.denyPathPrefixes;

# one database, and the filter admits exactly it
assert builtins.match opt.dbfilter opt.db_name != null;
assert builtins.match opt.dbfilter "${opt.db_name}-rehearsal" == null;
assert pg.enable;
assert lib.any (u: u.name == opt.db_user && u.ensureDBOwnership) pg.ensureUsers;
assert lib.elem opt.db_name pg.ensureDatabases;
# the socket Odoo connects to is a path, not a host name (peer authentication)
assert lib.hasPrefix "/" opt.db_host;
# every process Odoo may run can fill its pool without PostgreSQL running out:
# the workers, the gevent worker and the master with its cron thread
assert opt.db_maxconn * (cfg.workers + 2) <= pg.settings.max_connections;

# the admin password: not in anything the module renders into the store, and read
# from the credential the unit is given instead
assert !(opt ? admin_passwd);
assert !(lib.any (n: lib.hasInfix "passwd" n || lib.hasInfix "password" n) (lib.attrNames opt));
assert unit.serviceConfig.ExecStart != "${cfg.package}/bin/odoo";
assert lib.hasSuffix "-odoo-start" unit.serviceConfig.ExecStart;
assert lib.elem "adminPassword:${secrets.secretPaths.odooAdminPassword}"
  unit.serviceConfig.LoadCredential;
assert lib.hasPrefix "op://Homelab/" secrets.secrets.odooAdminPassword.reference;
assert secrets.secrets.odooAdminPassword.owner == "root";
# the secret's restart hook names a unit that exists
assert lib.all (s: hestia.systemd.services ? ${s}) secrets.secrets.odooAdminPassword.services;

# the addons Odoo is given are the ones it will look for, unquoted (nixpkgs'
# module shell-quotes them, and Odoo 19 then skips every entry with a warning)
assert odoo.addons == cfg.ocaAddons ++ cfg.otenyAddons ++ cfg.addons;
assert lib.splitString "," opt.addons_path == map (p: "${p}") odoo.addons;
assert !(lib.hasInfix "'" opt.addons_path);
# each pinned repository contributes at least one module directory
assert lib.all (p: p.modules != [ ]) cfg.ocaAddons;

# the six Oteny community modules are the ones in the addons path, one
# derivation each, and nothing from the rest of that repository rode along
assert lib.length cfg.otenyAddons == 6;
assert
  (lib.sort lib.lessThan (map (p: p.moduleName) cfg.otenyAddons)) == (lib.sort lib.lessThan [
    "oteny_base"
    "oteny_audit"
    "oteny_home"
    "oteny_oops"
    "oteny_shortcut"
    "oteny_color_scheme"
  ]);
assert lib.all (p: lib.hasPrefix "19.0" p.version) cfg.otenyAddons;
# every Oteny module is pinned to the same commit of the same repository
assert lib.all (p: p.src == (lib.head cfg.otenyAddons).src) cfg.otenyAddons;
# auth_oidc imports python-jose, so the package has to carry it
assert lib.any (d: lib.hasInfix "python-jose" d.name) cfg.package.dependencies;
# account_peppol declares phonenumbers as an external dependency; a migrated Odoo Online
# database has that module installed, and `odoo -u base` fails without it
assert lib.any (d: lib.hasInfix "phonenumbers" d.name) cfg.package.dependencies;
# and PyPDF2, which odoo19 imports, is permitted on this host and nowhere else
assert lib.any (p: lib.hasInfix "pypdf2" p) hestia.nixpkgs.config.permittedInsecurePackages;
assert
  !(lib.any (p: lib.hasInfix "pypdf2" p) (off.nixpkgs.config.permittedInsecurePackages or [ ]));

# memory and the OOM killer: Odoo's own ceiling is above its own trigger, and the
# kernel reaches for Odoo before it reaches for the database
assert opt.limit_memory_hard > opt.limit_memory_soft;
assert opt.limit_time_real > opt.limit_time_cpu;
assert cfg.workers > 0;
assert opt.workers == cfg.workers;
assert unit.serviceConfig.MemoryMax == cfg.memoryMax;
assert
  unit.serviceConfig.OOMScoreAdjust > hestia.systemd.services.postgresql.serviceConfig.OOMScoreAdjust;
assert unit.serviceConfig.Restart == "always";
# the first start creates the database; it must be allowed to take longer than the
# 90 s systemd gives a service by default
assert unit.serviceConfig.TimeoutStartSec != null;
assert odoo.autoInit;

# the Kanidm client: its callback and landing page are on the public host, it is the
# one client that needs RS256, and the sign-in does not go through the router's gate
assert access.members != [ ];
assert access.oidc != null;
assert lib.all (u: lib.hasPrefix "https://${site.host}/" u) access.oidc.originUrls;
assert lib.hasPrefix "https://${site.host}" access.oidc.originLanding;
assert access.oidc.legacyCrypto;
assert lib.elem "openid" access.oidc.scopes;
assert !access.gate;
# the client reaches the identity host's provisioning, declared by this host
assert
  nixosConfigurations.identity.config.homelab.identity.provisionState.systems.oauth2.odoo.originUrl
  == access.oidc.originUrls;
assert
  nixosConfigurations.identity.config.homelab.identity.provisionState.systems.oauth2.odoo.enableLegacyCrypto;
assert nixosConfigurations.identity.config.homelab.identity.access.odoo.declaredBy == "hestia";
# and no other client was given the legacy signing algorithm
assert
  lib.attrNames (
    lib.filterAttrs (
      _: c: c.enableLegacyCrypto or false
    ) nixosConfigurations.identity.config.homelab.identity.provisionState.systems.oauth2
  ) == [ "odoo" ];

# a server that does not enable it gets nothing: no units, no ports, no secrets
assert !off.services.odoo.enable;
assert !off.services.postgresql.enable;
assert !(off.systemd.services ? odoo);
assert !(off.systemd.services ? postgresql);
assert !(off.hosting.traefik.public.sites ? odoo);
assert !(off.homelab.access ? odoo);
assert lib.all (p: !(lib.elem p offPorts)) [
  opt.http_port
  opt.gevent_port
  5432
];
assert
  !(lib.any (n: lib.hasInfix "odoo" n) (lib.attrNames off.services.onepassword-secrets.secrets));

# Odoo without the public entrypoints does not evaluate (the module's assertion)
assert !(ok withoutPublic);

pkgs.runCommand "hestia-odoo" { } "touch $out"
