# The Oteny community modules the owner wants on hestia's Odoo, from
# `https://github.com/otenycom/otenydoo` (public, branch `main`), pinned to one
# commit. The repository carries a dozen modules (`oteny_bot`, `riverflow`,
# `oteny_article`, `oteny_cloud_filestore`, `oteny_knowledge_sync`,
# `oteny_backup_trigger`, ...); only the six the owner named are copied out, the
# same way `odoo/addons.nix` copies named modules out of the OCA repositories -
# nothing else turns up in Odoo's apps list and the closure stays small.
#
# The repository has no LICENSE file; every manifest below says
# `"license": "LGPL-3"` (checked by hand, 2026-12-07, commit 4511937).
#
# One `fetchFromGitHub` for the whole repository, shared by six single-module
# derivations (one derivation per module, as `hosting.odoo.ocaAddons` already
# does one per OCA module), so `hosting.odoo.addons` carries exactly these six
# directories and not the rest of the repository. They are added to
# `addons_path` in odoo.nix, available but NOT installed - same as the OCA
# addons: the owner installs each from Apps once (docs/odoo.md).
{
  lib,
  pkgs,
  hostPlatform,
  ...
}:
let
  src = pkgs.fetchFromGitHub {
    owner = "otenycom";
    repo = "otenydoo";
    rev = "4511937d50320a5e255054c2fe6649f8fc0a4d95";
    hash = "sha256-rVmUByvsrrXYoc80qnsi0be0DvD+qeJliuzc0qKK2vI=";
  };

  # The manifest's `version` field, read off the pinned source (a fixed-output
  # derivation, so this does not need a build) rather than hand-copied, so a
  # bumped `rev` cannot leave a stale version behind unnoticed.
  manifestVersion =
    name:
    let
      manifestText = builtins.readFile "${src}/${name}/__manifest__.py";
      versionLine =
        lib.findFirst (lib.hasInfix ''"version"'')
          (throw "odoo19-addons-${name}: no \"version\" line in its __manifest__.py")
          (lib.splitString "\n" manifestText);
    in
    lib.elemAt (builtins.match ''.*"version": "([^"]*)".*'' versionLine) 0;

  otenyModule =
    name:
    pkgs.runCommandLocal "odoo19-addons-${name}"
      {
        passthru = {
          inherit src;
          moduleName = name;
          version = manifestVersion name;
        };
      }
      ''
        test -f ${src}/${name}/__manifest__.py || {
          echo "${name} is not a module in otenycom/otenydoo at ${src.rev}" >&2
          exit 1
        }
        mkdir -p "$out"
        cp -r ${src}/${name} "$out/${name}"
      '';

  otenyModuleNames = [
    "oteny_base"
    "oteny_audit"
    "oteny_home"
    "oteny_oops"
    "oteny_shortcut"
    "oteny_color_scheme"
  ];
in
lib.optionalAttrs hostPlatform.isLinux {
  options.hosting.odoo.otenyAddons = lib.mkOption {
    type = lib.types.listOf lib.types.package;
    readOnly = true;
    default = map otenyModule otenyModuleNames;
    defaultText = lib.literalMD ''
      six modules from `otenycom/otenydoo` (`oteny_base`, `oteny_audit`,
      `oteny_home`, `oteny_oops`, `oteny_shortcut`, `oteny_color_scheme`), each
      pinned to the same commit
    '';
    description = ''
      The pinned Oteny community addon directories, added to
      `services.odoo.addons` ahead of `hosting.odoo.addons`. Read-only: the pin
      belongs to this file. `oteny_audit` and `oteny_home` are applications in
      Odoo's own apps list; `oteny_base`, `oteny_oops`, `oteny_shortcut` and
      `oteny_color_scheme` are not, which only changes how Apps lists them, not
      whether they can be installed.
    '';
  };
}
