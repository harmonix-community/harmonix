# A user's service manager starts at their first login, is shared by the others, and stops after
# the last. The logins are real ones, over SSH and at a getty, so it is PAM that starts it.
{
  pkgs,
  lib,
  backend,
  manager,
}:
let
  coreLib = import ../providers/core/lib.nix { inherit pkgs lib; };
  shell = import ../lib/shell.nix { inherit pkgs lib; };
  inherit (coreLib) markerDir;
  systemd = backend == "systemd";

  # fixed, for a machine that lives a minute
  keys = pkgs.runCommand "ssh-test-key" { nativeBuildInputs = [ pkgs.openssh ]; } ''
    mkdir -p $out
    ssh-keygen -t ed25519 -N "" -C harmonix-test -f $out/id_ed25519
  '';

  # coreLib.daemon, which also writes down its environment
  daemon =
    name:
    shell.write "harmonix-daemon-${name}" ''
      ${lib.getExe' pkgs.busybox "env"} > ${markerDir}/${name}.env
      ${lib.getExe' pkgs.busybox "sleep"} infinity &
      wait
    '';
in
{
  name = "user-login-${if manager == "none" then backend else manager}";

  nodes.machine =
    { config, ... }:
    {
      imports = [ (import ../providers/core/base.nix { inherit backend coreLib; }) ];

      services.openssh.enable = true;
      services.dbus.enable = true;
      services.elogind.enable = lib.mkIf (manager == "elogind") true;
      services.sessiond.enable = lib.mkIf (manager == "sessiond") true;
      services.polkit.enable = lib.mkIf systemd true;

      environment.systemPackages = [ pkgs.procps ];

      # a keyboard for the driver to type on; see getty-login
      virtualisation.qemu.extraArgs = [
        "-device"
        "virtio-keyboard-pci"
      ];

      # hunter2
      users.users.alice = {
        isNormalUser = true;
        uid = 3001;
        password = "$6$finixtest$XnkNVzZcIMosI5WKEF6TR4qvVcmPRQGzwoE0hpycLqVMHtufkCdmdnjGMhI1rIBwRLt6HSebAnSM.eDKf3ZmS/";
      };

      # no module provides this test's session
      providers.graphical.sessions.test.type = "wayland";

      providers.services.user.backend = config.providers.services.backend;

      # longer than a login takes on a loaded machine
      providers.services.user.stopDelay = 12;

      providers.services.users.alice = {
        sessionVariables.GREETING = "hello";
        units.login.agent.type.service.command = daemon "agent";
        units.graphical.panel.type.service.command = daemon "panel";
      };
    };

  testScript =
    { nodes, ... }:
    ''
      import re
      import shlex
      from datetime import timedelta

      ${coreLib.prelude}

      manager = "${manager}"
      systemd = ${if systemd then "True" else "False"}

      SSH = (
          "ssh -n -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
          " -o BatchMode=yes -o ConnectTimeout=10 -i /root/.ssh/id_ed25519 alice@127.0.0.1 "
      )


      def ssh(command):
          return machine.succeed(SSH + shlex.quote(command)).strip()


      def ssh_session(name, command=":"):
          """a session that lasts until `end(name)`"""
          script = f"{command}; touch /tmp/up-{name}; until [ -e /tmp/end-{name} ]; do sleep 0.2; done"
          machine.succeed(f"rm -f /tmp/up-{name} /tmp/end-{name}")
          machine.succeed(SSH + shlex.quote(script) + f" >/tmp/out-{name} 2>&1 &")
          machine.wait_until_succeeds(f"test -e /tmp/up-{name}", timeout=60)


      def end(name):
          machine.succeed(f"touch /tmp/end-{name}")


      def environment(unit):
          machine.wait_until_succeeds(f"test -s ${markerDir}/{unit}.env", timeout=60)
          lines = machine.succeed(f"cat ${markerDir}/{unit}.env").splitlines()
          return dict(line.split("=", 1) for line in lines if "=" in line)


      def cgroup_of(unit):
          pid = pid_of(unit).split()[0]
          return machine.succeed(f"cat /proc/{pid}/cgroup").strip().removeprefix("0::")


      def wait_stopped():
          machine.wait_until_fails("pgrep -u alice", timeout=timedelta(seconds=90))
          machine.wait_until_fails("pgrep -f '[-]-(manager|broker) alice'", timeout=timedelta(seconds=30))


      machine.start()
      wait_booted()
      machine.wait_until_succeeds("test -e /run/sshd.pid", timeout=120)
      machine.wait_until_succeeds("${lib.getExe' pkgs.netcat "nc"} -z 127.0.0.1 22", timeout=120)
      if manager != "none":
          machine.wait_until_succeeds(
              f"pgrep -x {manager} || pgrep -f '[l]ibexec/{manager}'", timeout=60
          )

      machine.succeed("install -d -m 700 /root/.ssh")
      machine.succeed("install -m 600 ${keys}/id_ed25519 /root/.ssh/id_ed25519")
      machine.succeed("install -d -o alice -m 700 /home/alice /home/alice/.ssh")
      machine.succeed(
          "install -o alice -m 600 ${keys}/id_ed25519.pub /home/alice/.ssh/authorized_keys"
      )

      with subtest("nobody is logged in, and nothing of alice's runs"):
          machine.fail("pgrep -u alice")

      with subtest("an ssh login starts the login units"):
          ssh_session("a", "env")
          variables = environment("agent")
          print(variables)
          assert variables["GREETING"] == "hello"
          assert variables["HOME"] == "/home/alice"
          assert variables["USER"] == "alice"
          assert variables["XDG_RUNTIME_DIR"] == "/run/user/3001"
          assert "/etc/profiles/per-user/alice/bin" in variables["PATH"], variables["PATH"]
          for name in ["XDG_SESSION_ID", "SSH_CONNECTION", "PAM_USER"]:
              assert name not in variables, name

      with subtest("but not the graphical ones"):
          machine.sleep(3)
          assert pid_of("panel") is None, "a graphical unit started without a display"

      with subtest("the login has the bus of the manager"):
          login = machine.succeed("cat /tmp/out-a")
          address = "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/3001/bus"
          assert address in login, login
          assert variables["DBUS_SESSION_BUS_ADDRESS"].startswith("unix:path=/run/user/3001/bus")
          ssh("dbus-send --session --print-reply --dest=org.freedesktop.DBus / org.freedesktop.DBus.GetId")

      if not systemd:
          with subtest("the manager is in no session's cgroup"):
              assert cgroup_of("agent") == "/user/manager-alice/delegated/login/agent", cgroup_of("agent")

      with subtest("a login at a terminal shares it, and outlives the first"):
          agent = pid_of("agent")
          machine.wait_until_tty_matches("1", "login: ", timeout=90)
          machine.wait_until_succeeds("grep -q 'Virtio Keyboard' /proc/bus/input/devices", timeout=15)
          machine.send_chars("alice\n")
          machine.wait_until_tty_matches("1", "Password: ", timeout=15)
          machine.send_chars("hunter2\n")
          machine.sleep(3)
          machine.send_chars("echo $DBUS_SESSION_BUS_ADDRESS > /tmp/tty\n")
          machine.wait_until_succeeds("grep -q /run/user/3001/bus /tmp/tty", timeout=30)

          end("a")
          machine.sleep(16)
          assert pid_of("agent") == agent, "the first logout took another session's units"

      with subtest("the graphical units start in the session with the display"):
          ssh_session(
              "b",
              "cat /proc/self/cgroup > /tmp/cg-b; "
              "WAYLAND_DISPLAY=wayland-7 ${nodes.machine.config.providers.services.user.sessionLauncher}"
              " -- sleep 3600 & sleep 1",
          )
          variables = environment("panel")
          assert variables["WAYLAND_DISPLAY"] == "wayland-7", variables
          assert pid_of("agent") == agent, "a graphical session restarted a login unit"
          if not systemd:
              session = machine.succeed("cat /tmp/cg-b").strip().removeprefix("0::").removesuffix("/session")
              assert cgroup_of("panel") == f"{session}/delegated/graphical/panel", cgroup_of("panel")
          machine.succeed("pkill -u alice -x -f 'sleep 3600'")
          machine.wait_until_fails("pgrep -f '[h]armonix-daemon-panel'", timeout=timedelta(seconds=60))
          end("b")
          machine.sleep(3)
          assert pid_of("agent") == agent, "closing the lock stopped a login unit"

      with subtest("the last logout stops everything, and leaves nothing"):
          machine.send_chars("exit\n")
          wait_stopped()
          machine.wait_until_fails("test -e /sys/fs/cgroup/user/manager-alice", timeout=timedelta(seconds=30))
          machine.wait_until_fails("test -e /run/user/3001", timeout=timedelta(seconds=30))

      if manager != "sessiond":
          with subtest("logins that follow each other share one"):
              machine.succeed("rm -f ${markerDir}/agent.env")
              ssh("true")
              environment("agent")
              agent = pid_of("agent")
              ssh("true")
              ssh("true")
              assert pid_of("agent") == agent, "a short login restarted the units"
              wait_stopped()

      with subtest("and a login starts it again"):
          machine.succeed("rm -f ${markerDir}/agent.env")
          ssh_session("c")
          variables = environment("agent")
          assert variables["XDG_RUNTIME_DIR"] == "/run/user/3001", variables
          machine.succeed("test -S /run/user/3001/bus")
          end("c")
          wait_stopped()

      machine.shutdown()
    '';
}
