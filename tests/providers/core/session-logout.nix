# ending a session stops the user's whole tree
#
# A logout is the session's payload exiting. The launcher then stops the user's supervisor, and
# the supervisor has to take every unit with it: runsvdir on TERM, for one, exits and leaves its
# services running. So this asserts on processes, not on the supervisor's answers, which a
# leftover tree would go on giving.
{
  pkgs,
  lib,
  backend,
  ...
}:
let
  coreLib = import ./lib.nix { inherit pkgs lib; };
in
{
  name = "providers.session-logout-${backend}";

  nodes.machine =
    { config, ... }:
    {
      imports = [ (import ./base.nix { inherit backend coreLib; }) ];

      # the service manager this row runs: harmonix-rc on the inits
      providers.services.user.backend = config.providers.services.backend;

      # systemd's session asks pid 1 to start the user's manager, which needs polkit's rule
      services.polkit.enable = backend == "systemd";

      environment.systemPackages = [ pkgs.procps ];

      users.users.alice = {
        group = "users";
        home = "/home/alice";
        uid = 3001;
      };

      # two, one requiring the other, so the tree has an edge to take down
      providers.services.users.alice.units.login = {
        agent.type.service.command = coreLib.daemon "agent";

        helper = {
          type.service.command = coreLib.daemon "helper";
          requires = [ "agent" ];
        };
      };
    };

  testScript =
    { nodes, ... }:
    ''
      from datetime import timedelta

      ${coreLib.prelude}

      machine.start()
      wait_booted()

      # login puts a session in a cgroup of its own (PAM), which the launcher sweeps at logout;
      # this test starts sessions without PAM, so it does that step itself
      enter = "${
        lib.optionalString (
          nodes.machine.config.providers.services.backend != "systemd"
        ) "harmonix-session-cgroup alice "
      }"

      machine.succeed("install -d -o 3001 -g 100 -m 700 /home/alice")
      machine.wait_until_succeeds("test -d /run/user-services/alice || test -d /run/user/3001", timeout=90)

      with subtest("a session starts her units"):
          # `sleep 3600` is the payload: her units' processes are named by coreLib.daemon, so
          # this matches the session and nothing else
          machine.succeed(
              enter + "setpriv --reuid=3001 --regid=100 --clear-groups "
              "${nodes.machine.config.providers.services.user.sessionLauncher} "
              "--user alice -- sleep 3600 >/run/session-launch.log 2>&1 &"
          )
          machine.wait_until_succeeds("pgrep -u alice -f '[h]armonix-daemon-agent'", timeout=90)
          machine.wait_until_succeeds("pgrep -u alice -f '[h]armonix-daemon-helper'", timeout=90)

      with subtest("logging out stops all of them, and her supervisor"):
          machine.succeed("pkill -u alice -x -f 'sleep 3600'")
          machine.wait_until_fails(
              "pgrep -u alice -f '[h]armonix-daemon-'", timeout=timedelta(seconds=60)
          )

          # nothing of hers is left at all: no supervisor, no logger, no session bus
          machine.wait_until_fails("pgrep -u alice", timeout=timedelta(seconds=60))

      with subtest("and a new session starts them again"):
          machine.succeed(
              enter + "setpriv --reuid=3001 --regid=100 --clear-groups "
              "${nodes.machine.config.providers.services.user.sessionLauncher} "
              "--user alice -- sleep 3600 >/run/session-launch-2.log 2>&1 &"
          )
          machine.wait_until_succeeds("pgrep -u alice -f '[h]armonix-daemon-helper'", timeout=90)

      with subtest("signalling the launcher ends the session the same way"):
          # what a display manager or a hangup does: the launcher itself is told to stop, and
          # has to take the payload, the tree and the bus down rather than die alone
          machine.succeed("pkill -TERM -u alice -f '[s]ession-launch'")
          machine.wait_until_fails("pgrep -u alice", timeout=timedelta(seconds=60))

      machine.shutdown()
    '';
}
