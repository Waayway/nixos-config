# VM test of the agy keyring (modules/server/agent/keyring.nix): the login user's
# Secret Service keyring starts unlocked at boot, keeps a secret across a restart of its
# daemon, is started by D-Bus activation when a client asks for it, and does not run for
# other users. Run on a Linux builder with KVM:
#   nix build --no-link -L .#checks.x86_64-linux.agent-keyring-vm
{ pkgs, lib }:
let
  loginUser = "iris";
  uid = 1001;
  env = "XDG_RUNTIME_DIR=/run/user/${toString uid} DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/${toString uid}/bus";
in
{
  name = "agent-keyring-vm";

  node.specialArgs = {
    hostPlatform = {
      isLinux = true;
      isDarwin = false;
      isServer = true;
    };
    user.name = loginUser;
  };

  nodes.machine =
    { ... }:
    {
      imports = [
        ../modules/server/agent/keyring.nix
        # keyring.nix defaults to the agent module's switch, which this test does not import.
        { options.homelab.agent.enable = lib.mkEnableOption "stub of the agent switch"; }
      ];
      homelab.agent.keyring.enable = true;

      users.users.${loginUser} = {
        isNormalUser = true;
        inherit uid;
        # As on the servers (users/user.nix): the user's systemd instance runs without a login.
        linger = true;
      };
      users.users.other = {
        isNormalUser = true;
        uid = 1002;
        linger = true;
      };
    };

  testScript = ''
    as_user = lambda cmd: f"/run/current-system/sw/bin/runuser -u ${loginUser} -- /run/current-system/sw/bin/env ${env} {cmd}"

    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("user@${toString uid}.service")
    machine.wait_until_succeeds(as_user("/run/current-system/sw/bin/systemctl --user is-active agy-keyring.service"), timeout=60)

    # Stores into the unlocked keyring without any prompt (a locked one would hang).
    machine.succeed(as_user("/run/current-system/sw/bin/sh -c 'echo -n tok123 | timeout 30 /run/current-system/sw/bin/secret-tool store --label=probe svc agy-probe'"))
    out = machine.succeed(as_user("timeout 30 /run/current-system/sw/bin/secret-tool lookup svc agy-probe"))
    assert out == "tok123", out

    # The password file is private to the user.
    perms = machine.succeed("stat -c '%a %U' /home/${loginUser}/.local/share/agy-keyring/password").strip()
    assert perms == "600 ${loginUser}", perms

    # Stop the daemon: the next client call must start OUR unit through bus activation,
    # unlocked, and still see the stored secret.
    machine.succeed(as_user("/run/current-system/sw/bin/systemctl --user stop agy-keyring.service"))
    machine.fail(as_user("/run/current-system/sw/bin/systemctl --user is-active agy-keyring.service"))
    out = machine.succeed(as_user("timeout 30 /run/current-system/sw/bin/secret-tool lookup svc agy-probe"))
    assert out == "tok123", out
    machine.succeed(as_user("/run/current-system/sw/bin/systemctl --user is-active agy-keyring.service"))
    n = machine.succeed("pgrep -c -u ${loginUser} gnome-keyring || true").strip()
    assert n == "1", f"expected one gnome-keyring-daemon, got {n}"

    # Other users do not get the keyring unit started.
    machine.wait_for_unit("user@1002.service")
    machine.fail("/run/current-system/sw/bin/runuser -u other -- /run/current-system/sw/bin/env XDG_RUNTIME_DIR=/run/user/1002 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1002/bus /run/current-system/sw/bin/systemctl --user is-active agy-keyring.service")
  '';
}
