{
  config,
  lib,
  pkgs,
  hostPlatform,
  user,
  ...
}:
# A Secret Service keyring for the login user on iris, so `agy` (Antigravity CLI) can keep
# its sign-in. agy stores its OAuth token only in the OS keyring (Linux: Secret Service
# over D-Bus); a headless server has none, so the login was lost with every session.
#
# gnome-keyring runs as a user unit of the login user, unlocked at start with a random
# password kept in ~/.local/share/agy-keyring/password (mode 0600, created on first
# start). That password is no protection against the user itself (the file sits next to
# the keyring, like the token file other CLIs write); it is what lets the keyring unlock
# without a PAM login, which SSH keys and Tailscale SSH never give. The D-Bus activation
# file below makes a client's first call start this unit instead of a locked daemon.
# Servers keep the user's systemd instance running (linger, users/user.nix), so the
# keyring is there at boot as well as after a login.
let
  cfg = config.homelab.agent.keyring;

  keyringStart = pkgs.writeShellApplication {
    name = "agy-keyring-start";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnome-keyring
      pkgs.systemd
    ];
    text = ''
      dir="''${XDG_DATA_HOME:-$HOME/.local/share}/agy-keyring"
      mkdir -p "$dir"
      chmod 700 "$dir"
      if [ ! -s "$dir/password" ]; then
        (umask 077; head -c 32 /dev/urandom | base64 -w0 > "$dir/password")
      fi
      # --unlock starts the daemon (it forks into the unit's cgroup) and unlocks, or on the
      # very first start creates, the login keyring with the password from stdin.
      gnome-keyring-daemon --unlock --components=secrets < "$dir/password" > /dev/null
      # Done once the daemon owns the bus name, so dependants and bus activation can rely on it.
      for _ in $(seq 50); do
        busctl --user status org.freedesktop.secrets > /dev/null 2>&1 && exit 0
        sleep 0.2
      done
      echo "gnome-keyring-daemon did not claim org.freedesktop.secrets" >&2
      exit 1
    '';
  };

  # Bus activation (org.freedesktop.secrets) goes to our unit, not to gnome-keyring's own
  # activation file, which would start a daemon nobody unlocks.
  secretsActivation = pkgs.writeTextDir "share/dbus-1/services/org.freedesktop.secrets.service" ''
    [D-BUS Service]
    Name=org.freedesktop.secrets
    Exec=${pkgs.coreutils}/bin/false
    SystemdService=agy-keyring.service
  '';
in
lib.optionalAttrs hostPlatform.isLinux {
  options.homelab.agent.keyring.enable = lib.mkOption {
    type = lib.types.bool;
    default = config.homelab.agent.enable;
    defaultText = lib.literalExpression "config.homelab.agent.enable";
    description = "Secret Service keyring for the login user, for CLIs that store tokens in it (agy).";
  };

  config = lib.mkIf cfg.enable {
    services.dbus.packages = [ secretsActivation ];

    # secret-tool, to look at what is stored.
    environment.systemPackages = [ pkgs.libsecret ];

    systemd.user.services.agy-keyring = {
      description = "Unlocked Secret Service keyring for agy";
      # The unit file is installed for every user; only the login user runs it.
      unitConfig.ConditionUser = user.name;
      wantedBy = [ "default.target" ];
      serviceConfig = {
        # The daemon forks away from the start script; the script returns once it owns the name.
        Type = "forking";
        ExecStart = lib.getExe keyringStart;
        Restart = "on-failure";
      };
    };
  };
}
