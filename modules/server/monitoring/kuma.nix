# Uptime Kuma (`homelab.monitoring.kuma.enable`, modules/server/monitoring/options.nix):
# services.uptime-kuma from the pinned nixpkgs (identical module at both pins; nothing here
# needs unstable's), nothing exposed by itself - the host that turns this on also wires its
# own route and, for hestia, a backup entry (hosts/servers/hestia.nix,
# modules/server/monitoring/kuma-monitor.nix). Kuma 2.x has no usable management API (v1's
# JSON import/export was removed in v2, and the maintained third-party wrappers top out at
# 1.23), so its monitors, the Discord notification provider and both instances' first admin
# user are one-time manual setup in the UI - nothing here can create them (docs/uptime-kuma.md).
{
  config,
  lib,
  hostPlatform,
  ...
}:
lib.optionalAttrs hostPlatform.isLinux {
  config = lib.mkIf config.homelab.monitoring.kuma.enable {
    services.uptime-kuma.enable = true;
  };
}
