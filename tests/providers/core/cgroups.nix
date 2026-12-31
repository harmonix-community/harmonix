# each unit runs in its own cgroup, and nothing it started outlives it
#
# `escapee` starts a process in a session of its own, out of reach of a process group kill. Only
# the cgroup still holds it. The cgroup's path differs by implementation (systemd names it after
# its slice and unit), so this asserts on what is in it, not on its name.
{
  pkgs,
  lib,
  backend,
  ...
}:
let
  shell = import ../../lib/shell.nix { inherit pkgs lib; };
  coreLib = import ./lib.nix { inherit pkgs lib; };
  busybox = lib.getExe' pkgs.busybox;
in
{
  name = "providers.cgroups-${backend}";

  nodes.machine =
    { ... }:
    {
      imports = [ (import ./base.nix { inherit backend coreLib; }) ];

      providers.services.cgroups.maint = { };

      providers.services.units = {
        escapee.type.service.command = shell.write "harmonix-daemon-escapee" ''
          ${busybox "setsid"} ${busybox "sleep"} 7777 &
          ${busybox "sleep"} infinity &
          wait
        '';

        tuned = {
          type.service.command = coreLib.daemon "tuned";
          cgroup.settings."pids.max" = 64;
        };

        elsewhere = {
          type.service.command = coreLib.daemon "elsewhere";
          cgroup.parent = "maint";
        };
      };
    };

  testScript = ''
    ${coreLib.prelude}


    def newest(pattern):
        # the newest match: on openrc, supervise-daemon's own command line names the daemon too
        return machine.succeed(f"pgrep -n -f '{pattern}'").strip()


    def cgroup_of(pid):
        line = machine.succeed(f"cat /proc/{pid}/cgroup").strip()
        return line.split("::", 1)[1]


    machine.start()
    wait_booted()

    with subtest("a unit runs in a cgroup of its own, with its settings"):
        machine.wait_until_succeeds("pgrep -f '[h]armonix-daemon-tuned'", timeout=60)
        path = cgroup_of(newest("[h]armonix-daemon-tuned"))
        assert path not in ("/", ""), f"tuned is in the root cgroup: {path!r}"
        assert machine.succeed(f"cat /sys/fs/cgroup{path}/pids.max").strip() == "64"

    with subtest("in the parent it names"):
        machine.wait_until_succeeds("pgrep -f '[h]armonix-daemon-elsewhere'", timeout=60)
        path = cgroup_of(newest("[h]armonix-daemon-elsewhere"))
        assert "maint" in path, f"elsewhere is not under maint: {path!r}"

    with subtest("what a unit starts shares its cgroup, even in a session of its own"):
        machine.wait_until_succeeds("pgrep -f '[s]leep 7777'", timeout=60)
        unit = cgroup_of(newest("[h]armonix-daemon-escapee"))
        stray = machine.succeed("pgrep -f '[s]leep 7777'").strip()
        assert cgroup_of(stray) == unit, f"{cgroup_of(stray)!r} is not {unit!r}"

    ${lib.optionalString (backend != "finit") ''
      # finit has no per-unit stop; see core/initctl-control.nix
      with subtest("and dies with it"):
          machine.succeed("initctl stop escapee")
          machine.wait_until_fails("pgrep -f '[h]armonix-daemon-escapee'", timeout=60)
          machine.wait_until_fails("pgrep -f '[s]leep 7777'", timeout=60)
    ''}
    machine.shutdown()
  '';
}
