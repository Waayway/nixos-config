# The community addons Odoo 19 needs on this host, and the Odoo package that can load
# them (`modules/server/hosting/odoo.nix` is the service itself).
#
# Odoo Community has neither a Kanidm login nor a BTW statement, so both come from the
# OCA, pinned to a commit of their 19.0 branch (`git ls-remote <url> 19.0`):
#
#   - `auth_oidc` (OCA/server-auth): OpenID Connect with the authorization code flow
#     and PKCE. Odoo's own `auth_oauth` only does the implicit flow, which Kanidm
#     refuses. It imports python-jose, which is why the Odoo package below is odoo19
#     with that library added. Note it validates the id_token with
#     `algorithms=["RS256"]` only (models/auth_oauth_provider.py), hence
#     `legacyCrypto` on the Kanidm client in odoo.nix.
#   - `l10n_nl_tax_statement` (OCA/l10n-netherlands): the BTW statement, which
#     Community's invoicing lacks. Its manifest depends on `report_xlsx`, so a third
#     repository (OCA/reporting-engine) is pinned for that module alone.
#
# Only the modules named here are copied out of a repository: nothing else turns up in
# Odoo's apps list (OCA/server-auth also holds auth_saml, password_security, ...) and
# the closure stays small on a 25 GB disk. The copy fails if a module is not in the
# revision any more, so a bumped `rev` cannot silently drop one.
#
# Nothing here is fetched on a host that does not set `hosting.odoo.enable`: these are
# option defaults, Nix forces them only when something reads them, and a `defaultText`
# keeps the NixOS option documentation from reading them either.
{
  lib,
  pkgs,
  hostPlatform,
  ...
}:
let
  # `addons_path` entries are directories that *contain* module directories, so the
  # output is one directory per repository with the wanted modules in it.
  ocaAddons =
    {
      name,
      repo,
      rev,
      hash,
      modules,
    }:
    let
      src = pkgs.fetchFromGitHub {
        owner = "OCA";
        inherit repo rev hash;
      };
    in
    pkgs.runCommandLocal "odoo19-addons-${name}" { passthru = { inherit src modules; }; } ''
      mkdir -p "$out"
      ${lib.concatMapStringsSep "\n" (m: ''
        test -f ${src}/${m}/__manifest__.py || {
          echo "${m} is not a module in OCA/${repo} ${rev}" >&2
          exit 1
        }
        cp -r ${src}/${m} "$out/${m}"
      '') modules}
    '';

  authOidc = ocaAddons {
    name = "auth-oidc";
    repo = "server-auth";
    rev = "357c210fc47d247b0a950ae2d02c9bb4ac2aebff";
    hash = "sha256-4Z1FFLb3SU5ageAgXDLVSKxSRd+qvadRpyqy1aLk7RI=";
    modules = [ "auth_oidc" ];
  };

  taxStatement = ocaAddons {
    name = "l10n-nl-tax-statement";
    repo = "l10n-netherlands";
    rev = "2eee813571613235ab657587acf155e8540ddf7b";
    hash = "sha256-e4n1Sobtcjitmmxi+uJNWb5tBSmUQ6pS9Sh/9QrXs/s=";
    modules = [ "l10n_nl_tax_statement" ];
  };

  reportXlsx = ocaAddons {
    name = "report-xlsx";
    repo = "reporting-engine";
    rev = "e6a79d3e5821b5b6463427ffb26df0f64b3bb95c";
    hash = "sha256-rbQpa686y/bEkrXf0y0SXrDOI0BKfsioQR8PLB9AXBE=";
    modules = [ "report_xlsx" ];
  };

  # odoo19 is a buildPythonApplication and does not pass its interpreter out, so take
  # it from one of its own dependencies: should nixpkgs move Odoo to another Python,
  # python-jose moves with it instead of landing in the environment twice.
  odooPython = (lib.head pkgs.odoo19.dependencies).pythonModule;

  # python-jose is what auth_oidc imports; phonenumbers is declared by account_peppol
  # (`external_dependencies`), which the migrated Odoo Online database has installed:
  # without it `odoo -u base` fails on that module (found in the migration rehearsal).
  odooWithAddonDeps = pkgs.odoo19.overridePythonAttrs (prev: {
    dependencies = prev.dependencies ++ [
      odooPython.pkgs.python-jose
      odooPython.pkgs.phonenumbers
    ];
  });
in
lib.optionalAttrs hostPlatform.isLinux {
  options.hosting.odoo = {
    package = lib.mkOption {
      type = lib.types.package;
      default = odooWithAddonDeps;
      defaultText = lib.literalMD "`pkgs.odoo19` with python-jose (`auth_oidc` imports it) and phonenumbers (`account_peppol` needs it) in its environment";
      description = ''
        The Odoo package. Its default is nixpkgs' odoo19 with python-jose added; a
        plain `pkgs.odoo19` cannot install `auth_oidc` (Odoo refuses a module whose
        `external_dependencies` are missing).
      '';
    };

    ocaAddons = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      readOnly = true;
      default = [
        authOidc
        taxStatement
        reportXlsx
      ];
      defaultText = lib.literalMD "`auth_oidc`, `l10n_nl_tax_statement` and its dependency `report_xlsx`, each pinned to a commit of its OCA 19.0 branch";
      description = ''
        The pinned OCA addon directories, added to `services.odoo.addons` ahead of
        `hosting.odoo.addons`. Read-only: the pins belong to this file, because the
        Odoo package has to match them (python-jose, phonenumbers).
      '';
    };
  };
}
