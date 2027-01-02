# a user's graphical units are locked until the session has a display
#
# The compositor here is a script that takes a while to create its socket, as a real one does. So
# there is a stretch of every session where the login units must be up and the graphical ones must
# not. Another compositor of the user's has its sockets there from the start.
{
  pkgs,
  lib,
  backend,
  ...
}:
let
  coreLib = import ./lib.nix { inherit pkgs lib; };
  shell = import ../../lib/shell.nix { inherit pkgs lib; };
  inherit (coreLib) markerDir;
  busybox = name: lib.getExe' pkgs.busybox name;

  # coreLib.daemon, which also writes down the display it was given, and when it was stopped
  daemon =
    name:
    shell.write "harmonix-daemon-${name}" ''
      ${coreLib.preamble}
      trap 'echo ${name} >> ${markerDir}/stopped; exit 0' TERM
      echo "''${WAYLAND_DISPLAY:-none} ''${DISPLAY:-none}" > ${markerDir}/${name}.display
      ${busybox "sleep"} infinity &
      wait
    '';

  compositor = shell.write "compositor" ''
    until [ -e ${markerDir}/compositor-go ]; do ${busybox "sleep"} 0.2; done
    ${lib.getExe pkgs.socat} UNIX-LISTEN:"$XDG_RUNTIME_DIR"/wayland-7,fork /dev/null &
    exec ${busybox "sleep"} 3600
  '';
in
{
  name = "providers.graphical-lock-${backend}";

  nodes.machine =
    { config, ... }:
    {
      imports = [ (import ./base.nix { inherit backend coreLib; }) ];

      # no module provides this test's session
      environment.graphicalSessions.test.type = "wayland";

      providers.services.user.backend = config.providers.services.backend;

      # systemd's session asks pid 1 to start the user's manager, which needs polkit's rule
      services.polkit.enable = backend == "systemd";

      environment.systemPackages = [ pkgs.procps ];

      users.users.alice = {
        group = "users";
        home = "/home/alice";
        uid = 3001;
      };

      providers.services.users.alice.units = {
        login.agent.type.service.command = daemon "agent";

        graphical = {
          # finishes, and must run again each time the lock opens
          prepare.type.oneshot.command = shell.write "prepare" ''
            ${coreLib.preamble}
            echo "''${WAYLAND_DISPLAY:-none}" >> ${markerDir}/prepared
          '';

          panel = {
            type.service.command = daemon "panel";
            requires = [ "prepare" ];
          };
          applet = {
            type.service.command = daemon "applet";
            # one of each, as graphical units may require login ones
            requires = [
              "panel"
              "agent"
            ];
          };
        };
      };
    };

  testScript =
    { nodes, ... }:
    let
      inherit (nodes.machine.config.providers.services) user;
      systemd = nodes.machine.config.providers.services.backend == "systemd";
      socat = lib.getExe pkgs.socat;
    in
    ''
      import re
      from datetime import timedelta

      ${coreLib.prelude}


      def session(arguments, variables=""):
          machine.succeed(
              "env -u DISPLAY -u WAYLAND_DISPLAY XDG_RUNTIME_DIR=/run/user/3001 "
              "harmonix-session run alice "
              f"env {variables} ${user.sessionLauncher} {arguments} >>/run/session-launch.log 2>&1 &"
          )


      machine.start()
      wait_booted()

      machine.succeed("install -d -o 3001 -g 100 -m 700 /home/alice /run/user/3001")

      # a compositor of another session, and the socket of one that is gone
      as_alice = (
          "setpriv --reuid=3001 --regid=100 --clear-groups "
          "env HOME=/home/alice XDG_RUNTIME_DIR=/run/user/3001 "
      )
      for number in [0, 1]:
          machine.succeed(
              as_alice + f"${socat} UNIX-LISTEN:/run/user/3001/wayland-{number},fork /dev/null"
              " >/dev/null 2>&1 &"
          )
          machine.wait_until_succeeds(f"test -S /run/user/3001/wayland-{number}", timeout=30)
      machine.succeed("pkill -KILL -u alice -f '[w]ayland-0'")
      machine.succeed("test -S /run/user/3001/wayland-0")

      with subtest("the login units are up before the compositor is"):
          session("--wayland -- ${compositor}")
          machine.wait_until_succeeds("test -e ${markerDir}/agent.display", timeout=120)
          machine.sleep(5)
          assert pid_of("panel") is None, "a graphical unit started without a display"
          assert marker("agent.display") == "none none", marker("agent.display")

      with subtest("the graphical units start once it is, with its display"):
          agent = pid_of("agent")
          machine.succeed("touch ${markerDir}/compositor-go")
          for unit in ["panel", "applet"]:
              machine.wait_until_succeeds(f"test -e ${markerDir}/{unit}.display", timeout=120)
              assert marker(f"{unit}.display") == "wayland-7 none", marker(f"{unit}.display")
          assert marker("prepared") == "wayland-7", marker("prepared")
          assert pid_of("agent") == agent, "starting the graphical units restarted a login unit"

      ${lib.optionalString (!systemd) ''
        with subtest("login and graphical units are in their own subgroups of the session"):
            for where, unit in [
                ("manager-alice/delegated/login", "agent"),
                (r"session-\d+/delegated/graphical", "panel"),
            ]:
                pid = pid_of(unit).split()[0]
                cgroup = machine.succeed(f"cat /proc/{pid}/cgroup").strip()
                assert re.fullmatch(rf"0::/user/{where}/{unit}", cgroup), cgroup
      ''}
      with subtest("initctl reports and stops both kinds"):
          # as alice: systemd lets nobody else, root included, talk to her manager
          for unit in ["agent", "panel", "applet"]:
              machine.wait_until_succeeds(
                  as_alice + f"initctl list | grep -E '^alice +{unit} +running$'", timeout=60
              )

          machine.succeed(as_alice + "initctl stop applet")
          machine.wait_until_fails("pgrep -f '[h]armonix-daemon-applet'", timeout=timedelta(seconds=60))
          machine.wait_until_fails(
              as_alice + "initctl list | grep -E '^alice +applet +running$'", timeout=timedelta(seconds=60)
          )
          assert pid_of("agent") == agent
          machine.succeed("rm -f ${markerDir}/stopped")

      with subtest("the graphical units stop first, and nothing is left"):
          machine.succeed("pkill -u alice -f '[w]ayland-1,'")
          if ${if systemd then "True" else "False"}:
              # no cgroup to find what the compositor left
              machine.succeed("pkill -u alice -f '[w]ayland-7,'")
          machine.succeed("pkill -u alice -x -f '.*sleep 3600'")
          machine.wait_until_fails("pgrep -u alice", timeout=timedelta(seconds=90))
          assert marker("stopped").split() == ["panel", "agent"], marker("stopped")

      with subtest("a session without a display starts only the login units"):
          machine.succeed("rm -f ${markerDir}/*.display /run/user/3001/wayland-*")
          session("-- sleep 3600")
          machine.wait_until_succeeds("test -e ${markerDir}/agent.display", timeout=120)
          machine.sleep(5)
          assert pid_of("panel") is None, "a graphical unit started without a display"

          machine.succeed("pkill -u alice -x -f '.*sleep 3600'")
          machine.wait_until_fails("pgrep -u alice", timeout=timedelta(seconds=90))

      with subtest("an x11 session has its display from the start"):
          machine.succeed("rm -f ${markerDir}/*.display ${markerDir}/prepared")
          session("-- sleep 3600", "DISPLAY=:7")
          machine.wait_until_succeeds("test -e ${markerDir}/applet.display", timeout=120)
          assert marker("applet.display") == "none :7", marker("applet.display")
          machine.succeed("pkill -u alice -x -f '.*sleep 3600'")
          machine.wait_until_fails("pgrep -u alice", timeout=timedelta(seconds=90))

      with subtest("only one session has the graphical units, and leaves the login units alone"):
          machine.succeed("rm -f ${markerDir}/*.display")
          # the supervisor belongs to this session, the lock to the two after it in turn
          session("-- sleep 3600")
          machine.wait_until_succeeds("test -e ${markerDir}/agent.display", timeout=120)
          agent = pid_of("agent")

          session("-- sleep 3601", "DISPLAY=:8")
          machine.wait_until_succeeds("test -e ${markerDir}/applet.display", timeout=120)
          panel = pid_of("panel")
          session("-- sleep 3602", "DISPLAY=:9")
          machine.wait_until_succeeds(
              "grep -q 'already belong to another session' /run/session-launch.log", timeout=60
          )
          machine.succeed("pkill -u alice -x -f '.*sleep 3602'")
          machine.wait_until_fails("pgrep -u alice -f '[s]leep 3602'", timeout=timedelta(seconds=60))
          assert pid_of("panel") == panel, "a session without the lock closed it"

          machine.succeed("pkill -u alice -x -f '.*sleep 3601'")
          machine.wait_until_fails("pgrep -f '[h]armonix-daemon-(panel|applet)'", timeout=timedelta(seconds=60))
          assert pid_of("agent") == agent, "closing the lock stopped a login unit"
          machine.wait_until_fails("pgrep -u alice -f '[s]leep 3601'", timeout=timedelta(seconds=60))

          machine.succeed("rm -f ${markerDir}/*.display")
          session("-- sleep 3603", "DISPLAY=:10")
          machine.wait_until_succeeds("test -e ${markerDir}/applet.display", timeout=120)
          assert marker("applet.display") == "none :10", "the lock reopened with the old display"
          assert pid_of("agent") == agent, "reopening the lock restarted a login unit"

      machine.shutdown()
    '';
}
