# A providers.init implementation backed by sinit (suckless.org), which only runs one child,
# reaps, and answers poweroff and reboot signals.
#
# It runs any service manager that offers providers.services.pid1.hosted. harmonix-rc is imported
# with it and is the default.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  rc = hlib.hosted;

  sinit' = pkgs.sinit.override {
    inherit (rc) rcinit rcshutdown;
  };
in
{
  options.providers.init.backend = lib.mkOption {
    type = lib.types.enum [ "sinit" ];
  };

  config = lib.mkMerge [
    (lib.mkIf (config.providers.init.backend == "sinit") {
      assertions = [
        rc.assertion
        rc.childAssertion
      ];

      providers.init.exec = [ (lib.getExe' sinit' "sinit") ];

      # sinit mounts nothing, so harmonix-init mounts these
      providers.services.initPaths = hlib.backends.bareInitPaths;

      # Shutdown is a signal to pid 1 (USR1 poweroff, INT reboot); sinit then runs rc.shutdown.
      # INT is also Ctrl-Alt-Del. halt is poweroff.
      providers.init.shutdownCommands =
        let
          signal =
            sig:
            toString (
              hlib.shell.write "sinit-${sig}" ''
                exec ${lib.getExe' pkgs.busybox "kill"} -s ${sig} 1
              ''
            );
        in
        {
          poweroff = signal "USR1";
          halt = signal "USR1";
          reboot = signal "INT";
        };
    })
  ];
}
