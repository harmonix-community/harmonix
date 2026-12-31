# a unit runs with what it declared, and a failed oneshot holds what requires it
#
# - `environment` reaches the command, values with spaces and quotes intact. runit once dropped
#   it.
# - `path` puts its packages on PATH.
# - a oneshot is ready only once it exits successfully, so a failed one never releases its
#   dependants. runit once latched it whatever the exit status.
{
  pkgs,
  lib,
  backend,
  ...
}:
let
  shell = import ../../lib/shell.nix { inherit pkgs lib; };
  coreLib = import ./lib.nix { inherit pkgs lib; };
  inherit (coreLib) markerDir preamble;

  sleep = lib.getExe' pkgs.busybox "sleep";
  value = "two words, 'single' and \"double\" quotes";
in
{
  name = "providers.execution-${backend}";

  nodes.machine =
    { config, ... }:
    {
      imports = [ (import ./base.nix { inherit backend coreLib; }) ];

      providers.services.units = {
        environment = {
          requires = [ "tmpfiles-setup" ];
          environment.PROBE = value;
          type.service.command = shell.write "harmonix-daemon-environment" ''
            ${preamble}
            printf '%s' "$PROBE" > ${markerDir}/environment
            exec ${sleep} infinity
          '';
        };

        # `hello` by name, which only `path` can resolve
        path = {
          requires = [ "tmpfiles-setup" ];
          path = [ pkgs.hello ];
          type.service.command = shell.write "harmonix-daemon-path" ''
            ${preamble}
            hello > ${markerDir}/path
            exec ${sleep} infinity
          '';
        };

        fails = {
          requires = [ "tmpfiles-setup" ];
          type.oneshot.command = shell.write "fails" ''
            ${preamble}
            ${lib.getExe' pkgs.busybox "touch"} ${markerDir}/fails.ran
            exit 1
          '';
        };

        after-fails = {
          requires = [ "fails" ];
          type.service.command = shell.write "harmonix-daemon-after-fails" ''
            ${preamble}
            ${lib.getExe' pkgs.busybox "touch"} ${markerDir}/after-fails.ran
            exec ${sleep} infinity
          '';
        };

        # base.nix's gate requires every unit; these two never become ready
        booted = lib.mkForce (
          coreLib.bootedUnit (
            removeAttrs config.providers.services.units [
              "fails"
              "after-fails"
            ]
          )
        );
      };
    };

  testScript = ''
    ${coreLib.prelude}

    machine.start()
    wait_booted()

    with subtest("environment reached the command intact"):
        machine.wait_until_succeeds("test -e ${markerDir}/environment", timeout=60)
        got = marker("environment")
        assert got == ${builtins.toJSON value}, f"PROBE was {got!r}"

    with subtest("path resolved the command's programs"):
        machine.wait_until_succeeds("test -e ${markerDir}/path", timeout=60)
        assert marker("path") == "Hello, world!", marker("path")

    with subtest("a failed oneshot holds what requires it"):
        machine.wait_until_succeeds("test -e ${markerDir}/fails.ran", timeout=60)
        # long enough for a backend that released it to have started the dependant
        machine.sleep(10)
        machine.fail("test -e ${markerDir}/after-fails.ran")

    machine.shutdown()
  '';
}
