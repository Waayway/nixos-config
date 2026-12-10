# The monitor's own small Uptime Kuma (`homelab.monitoring.kuma.enable`, options.nix):
# cross-watches hestia's instance, each paging through its own Discord webhook
# independently (docs/uptime-kuma.md). Published through the router's route mechanism
# like Grafana (`homelab.routes.kuma-monitor`), its backend firewalled to the router
# only - same shape as Grafana's `grafanaClients` rule below, just one source: Kuma has
# no Lodestar link-check equivalent, so that address is deliberately left out.
{
  config,
  lib,
  hostPlatform,
  inputs,
  ...
}:
let
  cfg = config.homelab.monitoring.server;
  kuma = config.homelab.monitoring.kuma;
  lan = config.homelab.lan;
  port = 3001;
  host = "kuma-monitor.vanwaaij.com";
  # The router's LAN address, from the flake (the host that serves the route).
  routerAddress = inputs.self.nixosConfigurations.router.config.homelab.lan.address;
  kumaRule =
    action:
    "iptables -w ${action} nixos-fw -p tcp -s ${routerAddress} --dport ${toString port} -j nixos-fw-accept";
in
lib.optionalAttrs hostPlatform.isLinux {
  config = lib.mkIf (cfg.enable && kuma.enable) {
    assertions = [
      {
        assertion = lan.address != null;
        message = "The monitor's Uptime Kuma route needs homelab.lan.address (the host file's netInterface.ip).";
      }
    ];

    # Only the router may reach this Kuma's backend port.
    networking.firewall.extraCommands = kumaRule "-A";
    networking.firewall.extraStopCommands = "${kumaRule "-D"} || true";

    homelab.routes.kuma-monitor = {
      inherit host;
      backend = "http://${lan.address}:${toString port}";
      public = false;
    };
  };
}
