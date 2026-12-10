# Our own programs and their tooling, per system: packages, apps, checks and dev
# shells. Today only the Proxmox VM template; the fleet manager moved to its own
# flake (github:Waayway/lodestar, see docs/lodestar.md). Read top to bottom: every
# name is defined before it is used.
{ inputs }:
let
  inherit (inputs.nixpkgs) lib;
  tools = import ./tools { inherit lib; };
  # Base image for new Proxmox VMs (template/proxmox.nix).
  proxmoxTemplate = inputs.nixos-generators.nixosGenerate {
    system = "x86_64-linux";
    format = "proxmox";
    modules = [ ./template/proxmox.nix ];
  };
in
{
  packages.x86_64-linux.proxmox-template = proxmoxTemplate;

  # Evaluation check of tools.routesFrom (tests/routes-from.nix); the asserts run at
  # evaluation, so `nix eval .#checks.x86_64-linux.routes-from.drvPath` proves it
  # without a Linux builder.
  checks.x86_64-linux.routes-from = import ./tests/routes-from.nix {
    pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
    inherit lib tools;
  };

  # Evaluation check of tools.monitoringTargetsFrom (tests/monitoring-targets-from.nix).
  checks.x86_64-linux.monitoring-targets-from = import ./tests/monitoring-targets-from.nix {
    pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
    inherit lib tools;
  };

  # Evaluation check of tools.accessFrom (tests/access-from.nix), same idea.
  checks.x86_64-linux.access-from = import ./tests/access-from.nix {
    pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
    inherit lib tools;
  };

  # Evaluation check of the identity module on router-test (tests/identity.nix).
  checks.x86_64-linux.identity = import ./tests/identity.nix {
    pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
    inherit lib;
    inherit (inputs.self) nixosConfigurations;
  };

  # Evaluation check of the router on router-test and router (tests/router.nix).
  checks.x86_64-linux.router = import ./tests/router.nix {
    pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
    inherit lib;
    inherit (inputs.self) nixosConfigurations;
  };

  # Evaluation check of the build cache wiring (tests/cache.nix).
  checks.x86_64-linux.cache = import ./tests/cache.nix {
    pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
    inherit lib;
    inherit (inputs.self) nixosConfigurations darwinConfigurations;
  };

  # Evaluation check of iris, the Hermes Agent VM (tests/agent.nix).
  checks.x86_64-linux.agent = import ./tests/agent.nix {
    pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
    inherit lib;
    inherit (inputs.self) nixosConfigurations;
  };

  # Evaluation check of Haru on the desktop (tests/haru.nix).
  checks.x86_64-linux.haru = import ./tests/haru.nix {
    pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
    inherit lib;
    inherit (inputs.self) nixosConfigurations;
  };

  # Evaluation check of the monitoring agent (tests/monitoring.nix).
  checks.x86_64-linux.monitoring = import ./tests/monitoring.nix {
    pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
    inherit lib;
    inherit (inputs.self) nixosConfigurations darwinConfigurations;
  };

  # Evaluation check of the Odoo module on hestia (tests/hestia-odoo.nix).
  checks.x86_64-linux.hestia-odoo = import ./tests/hestia-odoo.nix {
    pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
    inherit lib;
    inherit (inputs.self) nixosConfigurations;
  };

  # Evaluation check of the mail module on hestia (tests/hestia-mail.nix).
  checks.x86_64-linux.hestia-mail = import ./tests/hestia-mail.nix {
    pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
    inherit lib tools;
    inherit (inputs.self) nixosConfigurations;
  };

  # Evaluation check of the backup module on hestia (tests/hestia-backup.nix).
  checks.x86_64-linux.hestia-backup = import ./tests/hestia-backup.nix {
    pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
    inherit lib;
    inherit (inputs.self) nixosConfigurations;
  };

  # Evaluation check of tools.publicSitesFrom and of the probes the monitor builds from
  # it and from hosting.mail (tests/public-probes.nix).
  checks.x86_64-linux.public-probes = import ./tests/public-probes.nix {
    pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
    inherit lib tools;
    inherit (inputs.self) nixosConfigurations;
  };

  # Evaluation check of the trusted forwarders of the public ingress and of Cloudflare's
  # address ranges (tests/traefik-forwarded.nix).
  checks.x86_64-linux.traefik-forwarded = import ./tests/traefik-forwarded.nix {
    pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
    inherit lib tools;
    inherit (inputs.self) nixosConfigurations;
  };

  # Evaluation check of the Orakel hosting module (tests/hosting-orakel.nix).
  checks.x86_64-linux.hosting-orakel = import ./tests/hosting-orakel.nix {
    pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
    inherit lib tools inputs;
    inherit (inputs.self) nixosConfigurations;
  };

  # Evaluation check of themis, the host that serves Orakel (tests/themis-orakel.nix).
  checks.x86_64-linux.themis-orakel = import ./tests/themis-orakel.nix {
    pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
    inherit lib tools inputs;
    inherit (inputs.self) nixosConfigurations;
  };

  # Evaluation check of Uptime Kuma on hestia and the monitor (tests/monitoring-kuma.nix).
  checks.x86_64-linux.monitoring-kuma = import ./tests/monitoring-kuma.nix {
    pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
    inherit lib;
    inherit (inputs.self) nixosConfigurations;
  };

  # VM test of Odoo and PostgreSQL (tests/hestia-odoo-vm.nix); needs KVM.
  checks.x86_64-linux.hestia-odoo-vm =
    inputs.nixpkgs.legacyPackages.x86_64-linux.testers.runNixOSTest
      (
        import ./tests/hestia-odoo-vm.nix {
          pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
          inherit lib tools;
        }
      );

  # VM test of Stalwart and PostgreSQL (tests/hestia-mail-vm.nix), the full
  # 13-subtest suite against the real 1.x module; needs KVM.
  checks.x86_64-linux.hestia-mail-vm =
    inputs.nixpkgs.legacyPackages.x86_64-linux.testers.runNixOSTest
      (
        import ./tests/hestia-mail-vm.nix {
          pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
          upkgs = inputs.nixpkgs-unstable.legacyPackages.x86_64-linux;
          inherit lib tools;
        }
      );

  # VM test of the monitoring stack (tests/monitoring-vm.nix); needs KVM, so build it on
  # the Linux builder (AGENTS.md).
  checks.x86_64-linux.monitoring-vm =
    inputs.nixpkgs.legacyPackages.x86_64-linux.testers.runNixOSTest
      (
        import ./tests/monitoring-vm.nix {
          pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
          inherit lib tools;
        }
      );

  # VM test of the agy keyring on iris (tests/agent-keyring-vm.nix); needs KVM.
  checks.x86_64-linux.agent-keyring-vm =
    inputs.nixpkgs.legacyPackages.x86_64-linux.testers.runNixOSTest
      (
        import ./tests/agent-keyring-vm.nix {
          pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
          inherit lib;
        }
      );
}
