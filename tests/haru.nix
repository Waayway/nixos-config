# Evaluation check of Haru on hephaestus (modules/workstation/apps/haru.nix): the unit
# exists where the option is on, nothing wants it (it only runs when started by hand),
# it listens on loopback only, and hosts without the option get none of it.
{
  pkgs,
  lib,
  nixosConfigurations,
}:
let
  withHaru = lib.filterAttrs (_: c: c.config.workstation.haru.enable) nixosConfigurations;
  withoutHaru = lib.filterAttrs (_: c: !c.config.workstation.haru.enable) nixosConfigurations;
  unitOf = c: c.config.systemd.user.services.haru or null;
  wantedBy =
    c: lib.concatLists (lib.mapAttrsToList (_: s: s.wantedBy or [ ]) c.config.systemd.user.services);
in
# Somebody turns it on (the PC), or this check proves nothing about the others.
assert withHaru != { };
assert lib.all (c: unitOf c != null) (lib.attrValues withHaru);
# "Started by hand": no target pulls the unit in.
assert lib.all (
  c:
  !(lib.elem "haru.service" (c.config.systemd.user.targets.default.wants or [ ])) && unitOf c != null
) (lib.attrValues withHaru);
assert lib.all (c: !(lib.elem "default.target" (unitOf c).wantedBy)) (lib.attrValues withHaru);
# Local only: the page's microphone access and speech.cpp's no-auth server both depend on it.
assert lib.all (c: lib.hasInfix "--host 127.0.0.1" (unitOf c).serviceConfig.ExecStart) (
  lib.attrValues withHaru
);
# Everything else gets nothing.
assert lib.all (c: unitOf c == null) (lib.attrValues withoutHaru);
assert lib.all (c: !(lib.any (p: lib.getName p == "haru") c.config.environment.systemPackages)) (
  lib.attrValues withoutHaru
);
pkgs.runCommand "haru" { } "touch $out"
