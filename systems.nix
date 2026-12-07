# Every machine in this repo: NixOS and nix-darwin systems built from the host
# files in hosts/<category>/, plus the deploy-rs nodes. Read top to bottom:
# every name is defined before it is used.
{ inputs }:
let
  inherit (inputs) nixpkgs;
  inherit (nixpkgs) lib;

  version = "26.05";
  # acpx (modules/server/agent/, docs/agent.md): not in nixpkgs, packaged locally
  # (pkgs/acpx, out of modules/ so umport doesn't pick it up as a module).
  # kokoro-tts-server (modules/server/services/voice-tts.nix, docs/agent.md): same
  # reason, pkgs/kokoro-tts.
  overlays = [
    (final: _prev: {
      acpx = final.callPackage ./pkgs/acpx/package.nix { };
      agy = final.callPackage ./pkgs/agy/package.nix { };
      speech-cpp = final.callPackage ./pkgs/speech-cpp/package.nix { };
      kokoro-tts-server = final.callPackage ./pkgs/kokoro-tts/package.nix { };
    })
  ];

  # System builders (lib/) and helpers for modules (tools/), keyed by file name.
  builders = import ./lib { inherit lib; };
  tools = import ./tools { inherit lib; };

  # name -> host attrs (system, user, type, options, config, ...) from hosts/*/
  hosts = builders.discoverHosts { inherit lib; } ./hosts;

  isDarwinHost = host: lib.hasSuffix "darwin" host.system;
  nixosHosts = lib.filterAttrs (_: host: !(isDarwinHost host)) hosts;
  darwinHosts = lib.filterAttrs (_: host: isDarwinHost host) hosts;
  deployHosts = lib.filterAttrs (_: host: host ? deploy) hosts;

  # Shared arguments for the system builders in lib/.
  builderArgs = {
    inherit
      nixpkgs
      inputs
      version
      overlays
      tools
      builders
      ;
  };
  mkSystem = builders.mkSystem builderArgs;
  mkDarwin = builders.mkDarwin builderArgs;
  mkDeployNode = builders.mkDeployNode { inherit inputs; };

  nixosConfigurations = lib.mapAttrs mkSystem nixosHosts;
  darwinConfigurations = lib.mapAttrs mkDarwin darwinHosts;
  deployNodes = lib.mapAttrs (
    name: host: mkDeployNode name host nixosConfigurations.${name}
  ) deployHosts;
in
{
  inherit nixosConfigurations darwinConfigurations;
  deploy.nodes = deployNodes;
}
