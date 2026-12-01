# tools.monitoringTargetsFrom { nixosConfigurations }
#
# Every configuration's monitoring data, keyed by configuration name:
# `{ address, logBudgetMB, targets, declaredBy }`. Configurations without the
# `homelab.monitoring` option, with `agent.enable = false` or without a
# `homelab.monitoring.address` (which defaults to `homelab.lan.address`, so a host with
# neither is skipped) are left out, so a host that leaves the flake or turns its agent
# off vanishes from targets, tenants and alerts. A host with no LAN (hestia: Hetzner
# Cloud) still gets scraped once it sets `homelab.monitoring.address` to its Tailscale
# IP. Used as `tools.monitoringTargetsFrom { inherit lib; } { … }` (`tools/default.nix`
# imports the file as-is).
{ lib }:
{
  nixosConfigurations ? { },
}:
let
  usable =
    c:
    c.config ? homelab
    && c.config.homelab ? monitoring
    && c.config.homelab.monitoring.agent.enable
    && (c.config.homelab.monitoring.address or null) != null;
in
lib.mapAttrs (cname: c: {
  address = c.config.homelab.monitoring.address;
  logBudgetMB = c.config.homelab.monitoring.agent.logBudgetMB;
  targets = c.config.homelab.monitoring.targets;
  declaredBy = cname;
}) (lib.filterAttrs (_: usable) nixosConfigurations)
