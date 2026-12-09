{
  nixpkgs,
  overlays,
  inputs,
  version,
  tools,
  builders,
}:
name: hostAttrs:
let

  system = hostAttrs.system;
  user = hostAttrs.user;

  upkgs = import inputs.nixpkgs-unstable {
    inherit system;

    config.allowUnfree = true;
  };

  machineOptions = hostAttrs;
  type = machineOptions.type;
  isServer = machineOptions.type == "server";
  tags = machineOptions.tags or [ ];

  colors = tools.color { };

  machineConfig = machineOptions.config;

  baseConfig = ../modules/system.nix;

  # Lodestar membership, role and location (modules/common/lodestar/): `fleet` in the host file.
  fleet = tools.fleetFrom { inherit name machineOptions; };

  extraArgs = {
    inherit fleet;
    inherit version;
    currentUser = user;
    currentSystem = system;
    currentSystemName = name;
    currentVersion = version;
    inputs = inputs;

    color = colors;

    type = type;
    serverOptions = {
      useDefaultHardware = machineOptions.useDefaultHardware or null;
      isHomeServer = machineOptions.isHomeServer or null;
      netInterface = machineOptions.netInterface or null;
    };

    hardware-profiles =
      if machineOptions.options ? hardware && machineOptions.options.hardware ? profiles then
        machineOptions.options.hardware.profiles
      else
        [ ];

    tags = tags;

    upkgs = upkgs; # Unstable pkgs

    user = user;

    hostPlatform = {
      isLinux = true;
      isDarwin = false;
      isFramework = nixpkgs.lib.strings.hasPrefix "framework" type;
      isServer = isServer;
    };

    inherit tools;
    umport = builders.umport { lib = upkgs.lib; };
    importCurDir = builders.importCurDir upkgs.lib;
  };

  systemFunc = nixpkgs.lib.nixosSystem;

  homeManager =
    (builders.mkHome (
      if machineOptions.options ? home-manager && machineOptions.options.home-manager ? enable then
        machineOptions.options.home-manager.enable
      else
        false
    ) { })
      user
      extraArgs;

in
systemFunc rec {
  inherit system;

  specialArgs = extraArgs;

  modules = [
    { config = machineOptions.options or { }; }
    {
      nixpkgs.overlays = overlays;
      nixpkgs.config.allowUnfree = true;
      nixpkgs.hostPlatform = system;
      system.configurationRevision = inputs.self.rev or inputs.self.dirtyRev or "unknown";
      system.stateVersion = version;
      networking.hostName = name;
    }

    baseConfig

    machineConfig

    inputs.opnix.nixosModules.default
    inputs.lodestar.nixosModules.default
    inputs.hermes-agent.nixosModules.default
    homeManager
  ];
}
