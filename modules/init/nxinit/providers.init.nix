# A providers.init implementation backed by nxinit (github.com/bunless/nxinit), which only runs
# one child, reaps, and answers reboot and poweroff signals.
#
# It runs any service manager that offers providers.services.pid1.hosted. harmonix-rc is imported
# with it and is the default.
#
# pkgs/nxinit patches two things in: a configurable rc.init, and running rc.shutdown on a
# shutdown signal instead of rebooting at once. nxinit is WIP upstream; this is tested in VMs
# only.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  rc = hlib.hosted;

  # From pkgs/nxinit. Its rc.init and rc.shutdown paths are compiled in.
  nxinit' = pkgs.callPackage ../../../pkgs/nxinit {
    inherit (rc) rcinit rcshutdown;
  };
in
{
  options.providers.init.backend = lib.mkOption {
    type = lib.types.enum [ "nxinit" ];
  };

  config = lib.mkMerge [
    (lib.mkIf (config.providers.init.backend == "nxinit") {
      assertions = [ rc.assertion ];

      providers.init.exec = [ (lib.getExe' nxinit' "nxinit") ];

      # /dev/fd: nxinit execs through a file descriptor, so a script interpreter is handed
      # /dev/fd/N. udev creates /dev/fd only later, so harmonix-init links it before the exec. Not
      # needed once rc.init is an ELF.
      #
      # nxinit mounts nothing, so harmonix-init mounts these.
      providers.services.initPaths = {
        "/dev/fd".symlink.target = "/proc/self/fd";
      }
      // hlib.backends.bareInitPaths;

      # Shutdown is a signal to pid 1; nxinit then runs rc.shutdown.
      providers.init.shutdownCommands =
        let
          signal =
            sig:
            toString (
              pkgs.writeShellScript "nxinit-${sig}" ''
                exec ${lib.getExe' pkgs.coreutils "kill"} -s ${sig} 1
              ''
            );
        in
        {
          # USR1 reboots and USR2 powers off (sinit differs). halt is poweroff.
          #
          # Ctrl-Alt-Del does nothing: nxinit does not handle SIGINT.
          poweroff = signal "USR2";
          halt = signal "USR2";
          reboot = signal "USR1";
        };
    })
  ];
}
