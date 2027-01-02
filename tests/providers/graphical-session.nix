# a graphical session goes on without what it can do without
#
# The payload is the point of a login: a user whose services did not start, or whose login never
# went through PAM, still gets their compositor, and something says why there is nothing beside it.
#
# The supervisor here is `false`, forced over the backend's.
{
  name = "providers.graphical-session";

  nodes.machine =
    {
      pkgs,
      lib,
      hlib,
      ...
    }:
    {
      imports = [ ../lib/contract-base.nix ];

      # dinit, so that an implementation has claimed the user scope and `supervisor` exists to be
      # overridden. Nothing of dinit's actually runs here.
      init.dinit.userSupervisor.enable = true;

      environment.systemPackages = [ pkgs.procps ];

      # for the session bus
      services.dbus.enable = true;
      environment.graphicalSessions.test.type = "wayland";

      users.users.alice = {
        group = "users";
        home = "/home/alice";
        uid = 3001;
      };

      providers.services.user.implementations.dinit.supervisor.command = lib.mkForce (_user: [
        "${pkgs.busybox}/bin/false"
      ]);

      providers.services.users.alice.units.login.agent = {
        type.service.command = "${pkgs.busybox}/bin/true";
        requires = [ ];
      };

      # writes into alice's home, which only alice can: the logger runs as the session's user
      providers.services.users.alice.log.command = [
        "${hlib.shell.write "alice-log" ''
          ${pkgs.busybox}/bin/mkdir -p "$HOME/log"
          exec ${pkgs.busybox}/bin/cat >> "$HOME/log/$1"
        ''}"
        "%n"
      ];
    };

  testScript =
    { nodes, ... }:
    ''
      from datetime import timedelta

      machine.start()
      machine.wait_for_console_text("entering runlevel 2")

      machine.succeed("install -d -o 3001 -g 100 -m 700 /home/alice /run/user/3001")

      launcher = "${nodes.machine.config.providers.services.user.sessionLauncher}"

      with subtest("a session has the bus of its manager"):
          machine.succeed(
              "env -u DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR=/run/user/3001 "
              f"harmonix-session run alice {launcher} --log greeting "
              "-- sh -c 'echo \"bus is $DBUS_SESSION_BUS_ADDRESS\"; exec sleep infinity' "
              ">/run/session.log 2>&1 &"
          )
          machine.wait_until_succeeds("pgrep -u alice -x sleep", timeout=90)

      with subtest("--log pipes the session's output to the user's logger"):
          machine.wait_until_succeeds(
              "grep -q '^bus is unix:path=/run/user/3001/bus' /home/alice/log/greeting", timeout=30
          )
          machine.succeed("test \"$(stat -c %U /home/alice/log/greeting)\" = alice")
          machine.fail("grep -q 'bus is' /run/session.log")

      with subtest("a supervisor which fails is reported, once, and the session carries on"):
          report = "the supervisor for alice exited 1"
          machine.wait_until_succeeds(f"grep -q '{report}' /home/alice/log/manager", timeout=90)
          machine.sleep(3)
          count = machine.succeed(f"grep -c '{report}' /home/alice/log/manager").strip()
          assert count == "1", count
          machine.succeed("pgrep -u alice -x sleep")
          machine.succeed("pgrep -u alice -x dbus-daemon")

      with subtest("the manager and its bus end after the session"):
          machine.succeed("pkill -u alice -x -f 'sleep infinity'")
          machine.wait_until_fails("pgrep -u alice", timeout=timedelta(seconds=30))
          # a supervisor already gone is not waited for
          machine.fail("grep -q 'did not stop' /home/alice/log/manager")

      with subtest("without PAM there is a warning, and a bus of the session's own"):
          machine.succeed(
              "setpriv --reuid=3001 --regid=100 --clear-groups "
              "env -u DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR=/run/user/3001 "
              f"{launcher} -- sh -c 'echo \"bus is $DBUS_SESSION_BUS_ADDRESS\"; exec sleep infinity' "
              ">/run/session-2.log 2>&1 &"
          )
          machine.wait_until_succeeds("grep -q '^bus is unix:' /run/session-2.log", timeout=30)
          machine.succeed("grep -q 'no service manager' /run/session-2.log")
          machine.succeed("pkill -u alice -x -f 'sleep infinity'")
          machine.wait_until_fails("pgrep -u alice", timeout=timedelta(seconds=30))

      machine.shutdown()
    '';
}
