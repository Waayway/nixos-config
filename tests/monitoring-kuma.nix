# Evaluation check of Uptime Kuma: the generic module (modules/server/monitoring/kuma.nix,
# option in modules/server/monitoring/options.nix) and the two hosts that run it - hestia
# (publishes the UI as a Tailscale Service, backs up the database) and the monitor (its own
# small cross-watch instance, routed through the router only, same shape as Grafana's).
#
# Relationships, each with a failing twin:
#
#   - off by default: a plain server never runs services.uptime-kuma; turning the option on
#     does, listening on loopback (the nixpkgs module's own HOST/PORT defaults, which this
#     module does not override);
#   - hestia: the option is on, the UI is a Traefik route to that same loopback address, and
#     the database - plus the upload folder the package writes beside it
#     (confirmed from the 2.5.5 store path's server/database.js, not guessed) - sit in
#     hestia's existing restic job;
#   - the monitor: the option is on, its own route is published like Grafana's, and only the
#     router's LAN address may reach the backend port - not Lodestar's, which Grafana's own
#     rule also allows but Kuma's has no reason to;
#   - the unit's hardening (StateDirectory, DynamicUser, the capability/namespace
#     restrictions nixpkgs' module sets) is untouched by this module.
#
# The asserts run at evaluation: `nix eval .#checks.x86_64-linux.monitoring-kuma.drvPath`.
{
  pkgs,
  lib,
  nixosConfigurations,
}:
let
  hestia = nixosConfigurations.hestia.config;
  monitor = nixosConfigurations.monitor.config;
  off = nixosConfigurations.prod.config;

  extend = host: modules: (host.extendModules { inherit modules; }).config;
  has = lib.hasInfix;

  # ---- the generic module, on a host that otherwise never touches it -----------------------
  turnedOn = extend nixosConfigurations.prod [ { homelab.monitoring.kuma.enable = true; } ];
  loopback =
    c:
    c.services.uptime-kuma.settings.HOST or null == "127.0.0.1"
    && c.services.uptime-kuma.settings.PORT or null == "3001";
  notLoopback = extend nixosConfigurations.hestia [
    { services.uptime-kuma.settings.HOST = lib.mkForce "0.0.0.0"; }
  ];

  # ---- hestia: routed, and its database (plus uploads) backed up ---------------------------
  routed = c: (c.hosting.traefik.routes.kuma.backend or null) == "http://127.0.0.1:3001";
  unrouted = extend nixosConfigurations.hestia [ { hosting.traefik.routes = lib.mkForce { }; } ];

  repoOf = c: c.backup.restic.repos.${c.hosting.backup.repository}.local;
  backedUp =
    c:
    (repoOf c).sqlite.kuma or null == "/var/lib/uptime-kuma/kuma.db"
    && lib.elem "/var/lib/uptime-kuma/upload" (repoOf c).paths;
  noSqlite = extend nixosConfigurations.hestia [ { hosting.backup.sqlite = lib.mkForce { }; } ];
  noUpload = extend nixosConfigurations.hestia [
    { hosting.backup.extraPaths = lib.mkForce [ "/var/lib/orakel/data/uploads" ]; }
  ];

  # ---- the unit's hardening, untouched by this module ---------------------------------------
  serviceConfigOf = c: c.systemd.services.uptime-kuma.serviceConfig;
  hardened =
    c:
    let
      sc = serviceConfigOf c;
    in
    sc.DynamicUser
    && sc.StateDirectory == "uptime-kuma"
    && sc.ProtectSystem == "strict"
    && sc.NoNewPrivileges
    && sc.CapabilityBoundingSet == ""
    &&
      sc.RestrictAddressFamilies == [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
        "AF_NETLINK"
      ];
  weakened = extend nixosConfigurations.hestia [
    { systemd.services.uptime-kuma.serviceConfig.ProtectSystem = lib.mkForce "full"; }
  ];

  # ---- the monitor: on, routed like Grafana, reachable from the router only ------------------
  fw = monitor.networking.firewall;
  kumaLines = lib.filter (l: has "--dport 3001" l) (lib.splitString "\n" fw.extraCommands);
  routerOnly =
    kumaLines != [ ]
    && lib.all (l: has "-s 10.0.10.110" l && !(has "-s 10.0.10.170" l)) kumaLines
    && !(lib.elem 3001 fw.allowedTCPPorts);
  monitorRoute = c: c.homelab.routes."kuma-monitor" or null;
  monitorRouted =
    (monitorRoute monitor).backend or null == "http://10.0.10.140:3001"
    && (monitorRoute monitor).public or null == false;
  kumaOffOnMonitor = extend nixosConfigurations.monitor [
    { homelab.monitoring.kuma.enable = lib.mkForce false; }
  ];
in
# off by default, and the option turns it on, on loopback by the nixpkgs module's own defaults
assert !off.homelab.monitoring.kuma.enable;
assert !off.services.uptime-kuma.enable;
assert turnedOn.services.uptime-kuma.enable;
assert loopback turnedOn;

# hestia: on, routed, backed up (database and uploads), the twins are not
assert hestia.homelab.monitoring.kuma.enable;
assert hestia.services.uptime-kuma.enable;
assert loopback hestia;
assert !(loopback notLoopback);
assert routed hestia;
assert !(routed unrouted);
assert backedUp hestia;
assert !(backedUp noSqlite);
assert !(backedUp noUpload);

# the unit's hardening is the module's own, untouched
assert hardened hestia;
assert !(hardened weakened);

# the monitor: on, routed like Grafana, reachable from the router only - not Lodestar's,
# which has no reason to reach it
assert monitor.homelab.monitoring.kuma.enable;
assert monitor.services.uptime-kuma.enable;
assert routerOnly;
assert monitorRouted;
assert !(kumaOffOnMonitor.homelab.routes ? "kuma-monitor");

pkgs.runCommand "monitoring-kuma" { } "touch $out"
