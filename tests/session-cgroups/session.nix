# A login at a getty, through PAM, and the cgroup its session gets.
#
# Without a session manager harmonix's PAM step puts it in user/session-<pid> and removes that
# at logout. sessiond makes sessions beside its own cgroup, which is in `user`. elogind makes a
# top-level cgroup per session, and the PAM step writes `user`'s settings in it. System units
# stay in `system` throughout.
{ manager }:
{
  name = "session-cgroups-${manager}";

  nodes.machine = _: {
    services.mdevd.enable = true;
    providers.services.backend = "runit";
    services.getty.enable = true;
    services.dbus.enable = manager != "none";
    services.elogind.enable = manager == "elogind";
    services.sessiond.enable = manager == "sessiond";

    # what the session must carry, as a group or per session
    providers.services.cgroups.user."pids.max" = 512;

    # a keyboard for the driver to type on; see getty-login
    virtualisation.qemu.extraArgs = [
      "-device"
      "virtio-keyboard-pci"
    ];

    # hunter2
    users.users.alice = {
      isNormalUser = true;
      password = "$6$finixtest$XnkNVzZcIMosI5WKEF6TR4qvVcmPRQGzwoE0hpycLqVMHtufkCdmdnjGMhI1rIBwRLt6HSebAnSM.eDKf3ZmS/";
    };
  };

  testScript = ''
    import re

    manager = "${manager}"

    def cgroup_of(pid):
        return machine.succeed(f"cat /proc/{pid}/cgroup").strip().removeprefix("0::")

    machine.start()
    machine.wait_until_tty_matches("1", "login: ", timeout=90)
    machine.wait_until_succeeds("grep -q 'Virtio Keyboard' /proc/bus/input/devices", timeout=15)
    if manager != "none":
        machine.wait_until_succeeds(f"pgrep -x {manager} || pgrep -f '[l]ibexec/{manager}'", timeout=60)

    with subtest("a login gets a shell"):
        machine.send_chars("alice\n")
        machine.wait_until_tty_matches("1", "Password: ", timeout=15)
        machine.send_chars("hunter2\n")
        machine.sleep(3)
        machine.send_chars("cat /proc/self/cgroup > /tmp/cg\n")
        machine.wait_for_file("/tmp/cg", timeout=15)
        cg = machine.succeed("cat /tmp/cg").strip().removeprefix("0::")
        print(f"session cgroup: {cg}")

    with subtest("the session is where its manager puts it, with the user settings"):
        if manager == "none":
            assert re.fullmatch(r"/user/session-\d+", cg), cg
        elif manager == "sessiond":
            assert cg.startswith("/user/") and cg != "/user/sessiond", cg
        else:
            top = cg.split("/")[1]
            assert top not in ("", "system", "user"), cg
            session = cg.removesuffix("/leaf")
            assert machine.succeed(f"cat /sys/fs/cgroup{session}/pids.max").strip() == "512"
        if manager != "elogind":
            assert machine.succeed("cat /sys/fs/cgroup/user/pids.max").strip() == "512"

    with subtest("system units stay in system"):
        getty = machine.succeed("pgrep -f '[g]etty.*tty2'").split()[0]
        assert cgroup_of(getty).startswith("/system/"), cgroup_of(getty)
        if manager == "elogind":
            pid = machine.succeed("pgrep -f '[l]ibexec/elogind'").split()[0]
            assert cgroup_of(pid).startswith("/system/"), cgroup_of(pid)
        if manager == "sessiond":
            pid = machine.succeed("pgrep -x sessiond").split()[0]
            assert cgroup_of(pid) == "/user/sessiond", cgroup_of(pid)

    if manager == "none":
        with subtest("logging out removes the session's cgroup"):
            machine.send_chars("exit\n")
            machine.wait_until_fails(f"test -d /sys/fs/cgroup{cg}", timeout=30)

    machine.shutdown()
  '';
}
