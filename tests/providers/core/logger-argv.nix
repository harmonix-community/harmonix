# the logger gets its argv as written, spaces and all
#
# Each backend turns `providers.services.log.command` into its own syntax: a dinit `command =`
# line, a run script, a runscript variable. One that quoted for the wrong parser would hand the
# logger literal quote characters, or split an argument in two.
{
  pkgs,
  lib,
  backend,
  ...
}:
let
  shell = import ../../lib/shell.nix { inherit pkgs lib; };
  coreLib = import ./lib.nix { inherit pkgs lib; };
  inherit (coreLib) markerDir;

  # writes what it reads to the file its one argument names
  logger = shell.write "argv-logger" ''
    ${coreLib.preamble}
    exec ${lib.getExe' pkgs.busybox "cat"} >> "$1"
  '';
in
{
  name = "providers.logger-argv-${backend}";

  nodes.machine = {
    imports = [ (import ./base.nix { inherit backend coreLib; }) ];

    # one argument with a space and quote characters in it
    providers.services.log.command = [
      "${logger}"
      "${markerDir}/%n log 'q' \"d\""
    ];

    providers.services.units.talker = {
      requires = [ "tmpfiles-setup" ];
      type.service.command = shell.write "talker" ''
        echo talker-says-hello
        exec ${lib.getExe' pkgs.busybox "sleep"} infinity
      '';
    };
  };

  testScript = ''
    import shlex

    ${coreLib.prelude}

    machine.start()
    wait_booted()

    with subtest("the logger wrote to the file its argument named"):
        path = ${builtins.toJSON "${markerDir}/talker log 'q' \"d\""}
        machine.wait_until_succeeds(f"grep -q talker-says-hello {shlex.quote(path)}", timeout=60)

    machine.shutdown()
  '';
}
