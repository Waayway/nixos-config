# A host file's `fleet` value as the `fleet` specialArg (lib/mkSystem.nix, lib/mkDarwin.nix),
# read by modules/common/lodestar/agent.nix.
#
#   fleet = { member = true; role = "server"; location = "home"; };   # in the fleet
#   fleet = false;                                                    # not in the fleet (or no `fleet`)
#
# `role` ("server" | "workstation") and `location` (free-form: "home", "hetzner", ...) show in
# Lodestar's dashboard, and are required of every member so none is drawn as a server at
# home by default. `channel` defaults by folder: servers follow stable, workstations unstable.
{
  name,
  machineOptions,
}:
let
  fleetOptions = machineOptions.fleet or false;
  defaultChannel = if machineOptions.category == "servers" then "stable" else "unstable";
  required =
    option:
    fleetOptions.${option}
      or (throw ''${name}: `fleet` needs `${option}`: write fleet = { member = true; role = "server" | "workstation"; location = "home"; };'');
in
if fleetOptions == false then
  {
    member = false;
    role = null;
    location = null;
    channel = machineOptions.channel or defaultChannel;
  }
else if !builtins.isAttrs fleetOptions then
  throw "${name}: `fleet = ${builtins.toJSON fleetOptions};` is no longer a boolean for members: write fleet = { member = true; role = \"server\" | \"workstation\"; location = \"home\"; };"
else
  let
    member = required "member";
    role = if member then required "role" else fleetOptions.role or null;
    location = if member then required "location" else fleetOptions.location or null;
  in
  # Forced here, so a member without `role` or `location` fails the evaluation of the host.
  builtins.seq role (
    builtins.seq location {
      inherit member role location;
      channel = machineOptions.channel or defaultChannel;
    }
  )
