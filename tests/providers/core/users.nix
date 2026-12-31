# a unit which asks to run as someone runs as them
#
# Every implementation claims this - `supportedFeatures.user` is true on all four - but each
# arranges it differently: finit and dinit have it as a property of a service, runit borrows
# `chpst`, and s6 wraps the command in `s6-setuidgid`. An implementation which quietly ignored
# the request would run the unit as root, which is more privilege than was asked for rather than
# less, and nothing in the unit's own behaviour would show it.
#
# So the unit reports who it actually is, and the test reads it back. A oneshot too: a backend may
# run oneshots on a different path from services, as OpenRC runs them inside its own start().
{
  pkgs,
  lib,
  backend,
  ...
}:
let
  shell = import ../../lib/shell.nix { inherit pkgs lib; };
  coreLib = import ./lib.nix { inherit pkgs lib; };

  id = lib.getExe' pkgs.busybox "id";

  # writes down the user and group it is really running under, as `user:group`. `id` rather
  # than $USER, which is whatever the supervisor happened to export. A service then stays up.
  whoami =
    name: stay:
    shell.write "whoami-${name}" (
      ''
        ${coreLib.preamble}
        echo "$(${id} -un):$(${id} -gn)" > ${coreLib.markerDir}/${name}.user
      ''
      + lib.optionalString stay ''
        exec ${lib.getExe' pkgs.busybox "sleep"} infinity
      ''
    );
in
{
  name = "providers.users-${backend}";

  nodes.machine =
    { ... }:
    {
      imports = [ (import ./base.nix { inherit backend coreLib; }) ];

      # her own primary group, so the default is told apart from an explicit `group = "users"`
      users.groups.alice = { };
      users.users.alice = {
        isNormalUser = true;
        uid = 3001;
        group = "alice";
        extraGroups = [ "users" ];
      };

      providers.services.units = {
        # no group: her primary group
        as-alice = {
          type.service.command = whoami "as-alice" true;
          user = "alice";
          requires = [ "tmpfiles-setup" ];
        };

        once-as-alice = {
          type.oneshot.command = whoami "once-as-alice" false;
          user = "alice";
          requires = [ "tmpfiles-setup" ];
        };

        # a group that is not her primary one, checked where the backend supports `group`
        in-users = {
          type.service.command = whoami "in-users" true;
          user = "alice";
          group = "users";
          requires = [ "tmpfiles-setup" ];
        };

        # the control. Without it, an implementation which ran everything as root would pass
        # nothing here - but one which ran everything as alice would also look correct.
        as-root = {
          type.service.command = whoami "as-root" true;
          requires = [ "tmpfiles-setup" ];
        };
      };
    };

  testScript =
    { nodes, ... }:
    ''
      ${coreLib.prelude}

      machine.start()
      wait_booted()

      with subtest("every unit ran"):
          for name in ["as-alice", "once-as-alice", "in-users", "as-root"]:
              machine.wait_until_succeeds(f"test -e ${coreLib.markerDir}/{name}.user", timeout=120)

      with subtest("a unit with a user and no group runs as the user, in their primary group"):
          for name in ["as-alice", "once-as-alice"]:
              who = marker(f"{name}.user")
              assert who == "alice:alice", (
                  f"{name} asked to run as alice and ran as {who} - unhonoured, this is more "
                  "privilege than was asked for, not less"
              )

      if ${if nodes.machine.config.providers.services.supportedFeatures.group then "True" else "False"}:
          with subtest("a unit with a group runs in it"):
              who = marker("in-users.user")
              assert who == "alice:users", f"in-users asked for alice:users and ran as {who}"

      with subtest("and the one that asked for nothing still runs as root"):
          who = marker("as-root.user")
          assert who == "root:root", f"a unit which named no user ran as {who}"

      machine.shutdown()
    '';
}
