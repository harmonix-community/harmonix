# greetd logs alice in and runs a desktop session, as a display manager does on a real machine.
#
# The session goes through greetd's PAM stack (providers.session.pam) and through the
# session command a compositor module builds (providers.services.user.sessionCommand), so the
# payload stands in for a compositor and alice's unit for her user services. Logging out is the
# payload exiting: her units stop, her session's cgroup goes (without a session manager), and
# greetd shows its greeter.
{ backend }:
{
  name = "greetd-session-${backend}";

  nodes.machine =
    {
      config,
      pkgs,
      hlib,
      ...
    }:
    let
      # what a compositor shows of its session, then runs until the test logs it out
      payload = hlib.shell.write "fake-compositor" ''
        export PATH=${pkgs.busybox}/bin
        sed -n 's/^0:://p' /proc/self/cgroup > /tmp/session.cgroup
        echo "''${XDG_RUNTIME_DIR:-}" > /tmp/session.rundir
        while [ ! -e /tmp/logout ]; do sleep 0.2; done
      '';
    in
    {
      services.mdevd.enable = true;
      providers.services.backend = "runit";
      init.runit.userSupervisor.enable = true;

      services.dbus.enable = backend != "none";
      services.elogind.enable = backend == "elogind";
      services.sessiond.enable = backend == "sessiond";
      services.seatd.enable = backend != "elogind";

      services.greetd = {
        enable = true;
        settings.initial_session = {
          user = "alice";
          command = config.providers.services.user.sessionCommand {
            payload = [ payload ];
            desktopNames = [ "fake" ];
          };
        };
      };

      environment.systemPackages = [ pkgs.procps ];

      users.users.alice = {
        isNormalUser = true;
        # hunter2; greetd does not ask for it, but her account is not locked
        password = "$6$finixtest$XnkNVzZcIMosI5WKEF6TR4qvVcmPRQGzwoE0hpycLqVMHtufkCdmdnjGMhI1rIBwRLt6HSebAnSM.eDKf3ZmS/";
        uid = 3001;
      };

      providers.services.users.alice.units.agent.type.service.command =
        hlib.shell.write "alice-agent" "exec ${pkgs.busybox}/bin/sleep 1234567";
    };

  testScript = ''
    import re

    backend = "${backend}"

    def cgroup_of(pid):
        return machine.succeed(f"cat /proc/{pid}/cgroup").strip().removeprefix("0::")

    machine.start()

    with subtest("greetd logs alice in and runs her session"):
        machine.wait_for_file("/tmp/session.cgroup", timeout=120)
        cg = machine.succeed("cat /tmp/session.cgroup").strip()
        print(f"session cgroup: {cg}")

    with subtest("the session manager gave her a runtime directory"):
        rundir = machine.succeed("cat /tmp/session.rundir").strip()
        assert rundir == "/run/user/3001", rundir
        assert machine.succeed(f"stat -c %U {rundir}").strip() == "alice"

    with subtest("the session is laid out"):
        assert cg.endswith("/session"), cg
        session = cg.removesuffix("/session")
        if backend == "none":
            assert re.fullmatch(r"/user/session-\d+", session), session
        elif backend == "sessiond":
            assert session.startswith("/user/") and session != "/user/sessiond", session
        else:
            assert session.split("/")[1] not in ("", "system", "user"), session
        assert machine.succeed(f"stat -c %U /sys/fs/cgroup{session}/delegated").strip() == "alice"

    with subtest("her unit runs in her session's delegated cgroup"):
        machine.wait_until_succeeds("pgrep -u alice -f '[s]leep 1234567'", timeout=90)
        agent = machine.succeed("pgrep -u alice -f '[s]leep 1234567'").split()[0]
        assert cgroup_of(agent) == f"{session}/delegated/agent", cgroup_of(agent)

    with subtest("greetd stays a system unit"):
        greetd = machine.succeed("pgrep -o -x greetd").strip()
        assert cgroup_of(greetd).startswith("/system/"), cgroup_of(greetd)

    with subtest("logging out stops her units and brings the greeter back"):
        machine.succeed("touch /tmp/logout")
        machine.wait_until_fails("pgrep -u alice -f '[s]leep 1234567'", timeout=60)
        machine.wait_until_succeeds("pgrep -x agreety", timeout=60)
        machine.succeed("pgrep -o -x greetd")
        if backend == "none":
            machine.wait_until_fails(f"test -d /sys/fs/cgroup{session}", timeout=30)

    machine.shutdown()
  '';
}
