# Evaluation check of the probes that watch what hestia serves to the internet:
# `tools.publicSitesFrom` and the three blackbox jobs the monitor builds from it and from
# `hosting.mail` (modules/server/monitoring/exporters.nix), plus the alerts that read them
# (modules/server/monitoring/alerts.nix).
#
# It exists because of what slice A found: `probePaths` on the Odoo site was inert
# metadata, because nothing collected it. The assertions are therefore mostly about
# *reachability of the wiring* - every alert selects a job that exists, every probe goes
# to the exporter that is actually running, every port probed is a port the firewall
# opens - rather than about the values themselves:
#
#   - publicSitesFrom collects the sites of the hosts that have the public ingress on,
#     skips a configuration without the option or with it switched off, and refuses a
#     site name declared twice;
#   - the `public` job probes `https://<host><path>` for every `probePaths` entry of
#     every collected site and nothing else - so the mail site, which refuses every path
#     to everyone, is deliberately not probed;
#   - the `mail` and `mail-tls` jobs probe exactly the ports the mail server binds on a
#     non-loopback address, which are exactly the ports the firewall opens; the
#     management listener on loopback is not probed; the TLS job probes exactly the
#     listeners configured for implicit TLS; port 25 is probed by address and the rest by
#     the name the certificate has to match;
#   - all four probe jobs relabel to the address the blackbox exporter listens on;
#   - every `job=` an alert expression selects on is a job that exists in the scrape
#     configuration, and `route-down` no longer covers the new jobs, so one outage pages
#     once.
#
# The asserts run at evaluation: `nix eval .#checks.x86_64-linux.public-probes.drvPath`.
# It does not read the generated `blackbox.yml` (that is `builtins.toFile` plus
# `builtins.readFile`, which is what makes the pre-existing `monitoring` check fail under
# `nix flake check`), so that the module names in the jobs really exist in that file is
# checked on the command line instead - see the slice report.
{
  pkgs,
  lib,
  tools,
  nixosConfigurations,
}:
let
  publicSitesFrom = tools.publicSitesFrom { inherit lib; };
  sites = publicSitesFrom { inherit nixosConfigurations; };
  ok = v: (builtins.tryEval (builtins.deepSeq v v)).success;
  sorted = lib.sort (a: b: a < b);

  # The tool reads four attributes of a configuration, so these stand in for one: enough
  # to exercise the skipping and the duplicate check without evaluating a whole host.
  fake = enable: public: sites: {
    config.hosting.traefik = {
      inherit enable;
      public = {
        enable = public;
        inherit sites;
      };
    };
  };
  site = host: paths: {
    inherit host;
    probePaths = paths;
  };
  noOption = {
    config.unrelated = 1;
  };

  collected = publicSitesFrom {
    nixosConfigurations = {
      alpha = fake true true { a = site "a.example.org" [ "/" ]; };
      beta = fake true false { b = site "b.example.org" [ "/" ]; };
      gamma = fake false true { c = site "c.example.org" [ "/" ]; };
      plain = noOption;
    };
  };
  duplicate = publicSitesFrom {
    nixosConfigurations = {
      alpha = fake true true { same = site "a.example.org" [ "/" ]; };
      beta = fake true true { same = site "b.example.org" [ "/" ]; };
    };
  };

  # The monitor as it runs once rolled out, as tests/monitoring.nix does it.
  monitor =
    (nixosConfigurations.monitor.extendModules {
      modules = [ { homelab.monitoring.server.healthchecks.enable = lib.mkForce true; } ];
    }).config;
  prom = monitor.services.prometheus;
  bb = prom.exporters.blackbox;
  bbAddress = "${bb.listenAddress}:${toString bb.port}";
  job = n: lib.findFirst (j: j.job_name == n) null prom.scrapeConfigs;
  targetsOf = n: lib.concatMap (s: s.targets) (job n).static_configs;
  probeJobs = lib.filter (j: (j.metrics_path or "") == "/probe") prom.scrapeConfigs;
  exporterOf = j: (lib.last j.relabel_configs).replacement;

  rules = (lib.head monitor.services.grafana.provision.alerting.rules.settings.groups).rules;
  exprOf = hc: (lib.elemAt (lib.findFirst (r: r.labels.hc == hc) null rules).data 0).model.expr;
  # The job names a PromQL expression selects on: `job="x"` and `job=~"x|y"`.
  jobsIn =
    expr:
    lib.concatMap (lib.splitString "|") (
      lib.concatMap (x: if builtins.isList x then x else [ ]) (builtins.split ''job=~?"([^"]+)"'' expr)
    );

  hestia = nixosConfigurations.hestia.config;
  mail = hestia.hosting.mail;
  # portOf (string "host:port" -> port) is defined below, beside addrOf's old
  # home, and used on probe target strings; bindPort is the same idea for the
  # {port;tls;} records below, kept separate so neither call site silently
  # takes the other's input shape.
  portOf = b: lib.toInt (lib.last (lib.splitString ":" b));
  bindPort = x: x.port;
  # Stalwart's listeners. Hardcoded, same reason and same values as
  # modules/server/monitoring/exporters.nix's own mailListeners (slice E1:
  # Stalwart 1.x has no `services.stalwart.settings` any more to read this
  # back from - mail.nix's listener ports are unexposed `let` constants).
  # Was "independently of how exporters.nix reads them" before that port;
  # now both share the same hardcoded source, so this only still checks that
  # the probe wiring agrees with it, not that it was derived correctly.
  publicBinds = [
    {
      port = 25;
      tls = false;
    }
    {
      port = 587;
      tls = false;
    }
    {
      port = 993;
      tls = true;
    }
  ];
  publicPorts = sorted (map bindPort publicBinds);
  tlsPorts = sorted (map bindPort (lib.filter (x: x.tls) publicBinds));
  plainPorts = sorted (map bindPort (lib.filter (x: !x.tls) publicBinds));
  loopbackPorts = [ 8080 ];

  mailTargets = targetsOf "mail" ++ targetsOf "mail-tls";
  probedPorts = sorted (map portOf mailTargets);

  # Both directions: a job exists exactly when some host in the flake has what it probes.
  anyMail = lib.any (c: c.config.hosting.mail.enable or false) (lib.attrValues nixosConfigurations);
  anyProbePath = lib.any (s: s.probePaths != [ ]) (lib.attrValues sites);
in
# tools.publicSitesFrom: it collects, it skips, and it refuses a name twice
assert lib.attrNames collected == [ "a" ];
assert collected.a.declaredBy == "alpha";
assert collected.a.host == "a.example.org";
assert !(ok duplicate);
# over the real flake it finds the sites of the hosts that have the public ingress on,
# and every site it reports is really declared by the host it names
assert sites != { };
assert lib.all (
  n: nixosConfigurations.${sites.${n}.declaredBy}.config.hosting.traefik.public.sites ? ${n}
) (lib.attrNames sites);
assert lib.all (
  n:
  let
    s = nixosConfigurations.${sites.${n}.declaredBy}.config.hosting.traefik.public.sites.${n};
  in
  s.host == sites.${n}.host && s.probePaths == sites.${n}.probePaths
) (lib.attrNames sites);
assert lib.all (c: lib.all (n: sites ? ${n}) (lib.attrNames c.config.hosting.traefik.public.sites))
  (
    lib.filter (c: (c.config.hosting.traefik.public.enable or false)) (
      lib.attrValues nixosConfigurations
    )
  );

# the `public` job exists exactly when there is something to probe, and probes exactly
# `https://<host><path>` for every probePaths entry
assert (job "public" != null) == anyProbePath;
assert (job "public").metrics_path == "/probe";
assert (job "public").params.module == [ "http_2xx" ];
assert
  sorted (targetsOf "public") == sorted (
    lib.concatLists (lib.mapAttrsToList (_: s: map (p: "https://${s.host}${p}") s.probePaths) sites)
  );
# every target's labels name the site and the configuration that declared it
assert lib.all (
  sc: sites ? ${sc.labels.site} && sites.${sc.labels.site}.declaredBy == sc.labels.host
) (job "public").static_configs;
# Odoo's login page is probed; the mail host's site exists mostly to get a
# certificate and answers 403 to everyone, except its webmail (slice E3b,
# 2026-12-02): exactly `/webmail/` is probed, nothing else on that host
assert lib.elem "https://${hestia.hosting.traefik.public.sites.odoo.host}/web/login" (
  targetsOf "public"
);
assert mail.webmail == "bulwark";
assert lib.elem "https://${mail.hostName}/webmail/" (targetsOf "public");
assert lib.all (t: !(lib.hasInfix mail.hostName t) || lib.hasSuffix "/webmail/" t) (
  targetsOf "public"
);

# the mail jobs exist exactly when a host runs the mail server, and between them they
# probe exactly the ports it binds to the internet
assert (job "mail" != null) == anyMail;
assert (job "mail-tls" != null) == anyMail;
assert probedPorts == publicPorts;
assert sorted (map portOf (targetsOf "mail-tls")) == tlsPorts;
assert sorted (map portOf (targetsOf "mail")) == plainPorts;
assert tlsPorts != [ ] && plainPorts != [ ];
# a probe can only succeed where the firewall lets it through, and the loopback
# management listener is not probed at all
assert lib.all (p: lib.elem p hestia.networking.firewall.allowedTCPPorts) probedPorts;
assert !(lib.any (p: lib.elem p loopbackPorts) probedPorts);
# port 25 goes to the one address the flake writes down; everything else to the name the
# certificate has to match, which is also what blackbox sends as SNI
assert hestia.homelab.monitoring.publicAddress != null;
assert lib.elem "${hestia.homelab.monitoring.publicAddress}:25" mailTargets;
assert lib.all (t: lib.hasPrefix "${mail.hostName}:" t) (
  lib.filter (t: portOf t != 25) mailTargets
);
assert lib.all (
  sc: sc.labels.mail == nixosConfigurations.${sc.labels.host}.config.hosting.mail.hostName
) ((job "mail").static_configs ++ (job "mail-tls").static_configs);
# the TLS job is the only one asked to do TLS, and nothing probes a port twice
assert (job "mail").params.module != (job "mail-tls").params.module;
assert lib.length (lib.unique mailTargets) == lib.length mailTargets;

# every probe job is answered by the exporter that is actually running
assert lib.length probeJobs == 4;
assert lib.all (j: exporterOf j == bbAddress) probeJobs;
assert bb.enable;

# every job an alert selects on exists, so no alert is dead metadata
assert lib.all (j: job j != null) (
  lib.unique (lib.concatMap (r: jobsIn (lib.elemAt r.data 0).model.expr) rules)
);
assert
  jobsIn ''probe_success{job=~"mail|mail-tls"} == 0'' == [
    "mail"
    "mail-tls"
  ];
# and one outage pages once: the front-door alert no longer matches the new jobs
assert jobsIn (exprOf "route-down") == [ "blackbox" ];
assert lib.all (j: j == "public") (jobsIn (exprOf "public-site"));
assert
  sorted (lib.unique (jobsIn (exprOf "mail-port"))) == [
    "mail"
    "mail-tls"
  ];
# the certificate clause only reads the probes that do a TLS handshake
assert lib.hasInfix ''probe_ssl_earliest_cert_expiry{job="public"}'' (exprOf "public-site");
assert lib.hasInfix ''probe_ssl_earliest_cert_expiry{job="mail-tls"}'' (exprOf "mail-port");
assert !(lib.hasInfix ''probe_ssl_earliest_cert_expiry{job="mail"}'' (exprOf "mail-port"));
# a restart of the mail server (the certificate export does one on renewal) must not page
assert (lib.findFirst (r: r.labels.hc == "mail-port") null rules)."for" == "10m";

pkgs.runCommand "public-probes" { } "touch $out"
