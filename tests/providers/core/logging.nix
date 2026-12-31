# A unit's stdout and stderr reach syslog through providers.services.log, tagged with its name.
# So does a unit's that a switch added.
{
  pkgs,
  lib,
  testLib,
  backend,
  ...
}:
let
  shell = import ../../lib/shell.nix { inherit pkgs lib; };
  coreLib = import ./lib.nix { inherit pkgs lib; };

  talker =
    tag:
    shell.write "talker-${tag}" ''
      echo "${tag}-to-stdout"
      echo "${tag}-to-stderr" >&2
    '';

  base = {
    imports = [ (import ./base.nix { inherit backend coreLib; }) ];

    # the test harness sends syslog only to the console; this adds a file to read
    services.sysklogd.enable = true;
    services.sysklogd.extraConfig = "*.* /var/log/test.log";

    # each unit's output to syslog, tagged with the unit's name
    services.sissylog.enable = true;

    providers.services.units = {
      # talks once it starts, then stays up
      chatty-service = {
        type.service.command = shell.write "chatty-service" ''
          ${talker "service"}
          exec ${pkgs.busybox}/bin/sleep infinity
        '';
        requires = [ "syslogd" ];
      };

      chatty-oneshot = {
        type.oneshot.command = talker "oneshot";
        requires = [ "syslogd" ];
      };
    };
  };

  # adds a unit, which a switch starts
  next = {
    imports = [ base ];

    providers.services.units.chatty-newcomer = {
      type.service.command = shell.write "chatty-newcomer" ''
        ${talker "newcomer"}
        exec ${pkgs.busybox}/bin/sleep infinity
      '';
      requires = [ "syslogd" ];
    };
  };

  nextSystem = (testLib.evalNode "machine" next).config.system.topLevel;
  supported = (testLib.evalNode "machine" base).config.providers.services.switch.supported;
in
{
  name = "providers.logging-${backend}";

  nodes.machine = base;

  testScript = ''
    ${coreLib.prelude}

    machine.start()
    wait_booted()

    for line in ["service-to-stdout", "service-to-stderr", "oneshot-to-stdout", "oneshot-to-stderr"]:
        with subtest(f"{line} is in syslog"):
            machine.wait_until_succeeds(f"grep -h -- '{line}' /var/log/test.log", timeout=60)

    with subtest("lines are tagged with the unit's name"):
        machine.succeed("grep -h 'chatty-service.*service-to-stdout' /var/log/test.log")
        machine.succeed("grep -h 'chatty-oneshot.*oneshot-to-stderr' /var/log/test.log")
  ''
  + lib.optionalString supported ''

    with subtest("a unit a switch added is logged too"):
        machine.succeed(
            "set -o pipefail; ${nextSystem}/bin/switch-to-configuration test 2>&1 | tee /dev/console"
        )
        machine.wait_until_succeeds(
            "grep -h 'chatty-newcomer.*newcomer-to-stderr' /var/log/test.log", timeout=60
        )
  ''
  + ''

    machine.shutdown()
  '';
}
