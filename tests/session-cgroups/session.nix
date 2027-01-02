# A login at a getty, through PAM, and the cgroup its session gets.
#
# Without a session manager harmonix's PAM step puts it in user/session-<pid> and removes that
# at logout. sessiond makes sessions beside its own cgroup, which is in `user`. elogind makes a
# top-level cgroup per session, and the PAM step writes `user`'s settings in it. System units
# stay in `system` throughout. Each session is laid out as <session>/session, holding the login,
# and <session>/delegated, the user's, for their units.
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

    with subtest("the session is where its manager puts it, laid out, with the user settings"):
        # the login runs in <session>/session
        assert cg.endswith("/session"), cg
        session = cg.removesuffix("/session")
        if manager == "none":
            assert re.fullmatch(r"/user/session-\d+", session), session
        elif manager == "sessiond":
            assert session.startswith("/user/") and session != "/user/sessiond", session
        else:
            top = session.split("/")[1]
            assert top not in ("", "system", "user"), session
            assert machine.succeed(f"cat /sys/fs/cgroup{session}/pids.max").strip() == "512"
        if manager != "elogind":
            assert machine.succeed("cat /sys/fs/cgroup/user/pids.max").strip() == "512"

    with subtest("the user owns <session>/delegated, and can place a unit there"):
        delegated = f"/sys/fs/cgroup{session}/delegated"
        assert machine.succeed(f"stat -c %U {delegated}").strip() == "alice"
        # what a user unit's wrapper does: make its cgroup and move in, from the session
        machine.send_chars(
            f"mkdir {delegated}/probe && echo $$ > {delegated}/probe/cgroup.procs && "
            "cat /proc/self/cgroup > /tmp/moved\n"
        )
        machine.wait_for_file("/tmp/moved", timeout=15)
        moved = machine.succeed("cat /tmp/moved").strip().removeprefix("0::")
        assert moved == f"{session}/delegated/probe", moved

    with subtest("system units stay in system"):
        getty = machine.succeed("pgrep -f '[g]etty.*tty2'").split()[0]
        assert cgroup_of(getty).startswith("/system/"), cgroup_of(getty)
        # elogind moves itself to the root cgroup when it starts; nothing to check there
        if manager == "sessiond":
            pid = machine.succeed("pgrep -x sessiond").split()[0]
            assert cgroup_of(pid) == "/user/sessiond", cgroup_of(pid)

    if manager == "none":
        with subtest("logging out removes the session's cgroup"):
            machine.send_chars("exit\n")
            try:
                machine.wait_until_fails(f"test -d /sys/fs/cgroup{session}", timeout=30)
            except Exception:
                # what kept it: the tree, and who is still in it
                print(machine.execute(
                    f"for d in $(find /sys/fs/cgroup{session} -type d); do "
                    "echo \"$d: $(cat $d/cgroup.procs | tr '\\n' ' ')\"; done; "
                    "ls -la /run/harmonix-sessions/*/sessions"
                )[1])
                raise

    machine.shutdown()
  '';
}
