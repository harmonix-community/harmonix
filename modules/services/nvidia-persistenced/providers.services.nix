# services.nvidia-persistenced as providers.services units
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.nvidia-persistenced;
  runtimeDir = "/var/run/nvidia-persistenced";

in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.nvidia-persistenced = {
      inherit (cfg) user group;

      description = "NVIDIA persistence daemon";
      requires = [ "tmpfiles-setup" ] ++ hlib.units.present [ "syslogd" ];

      type.service = {
        command = "${lib.getExe cfg.package} " + lib.escapeShellArgs cfg.extraArgs;

        # no `fork` fallback: runsv and s6-supervise would restart the forking daemon forever, so
        # backends that cannot watch a pidfile are refused
        readiness.waitFor.pidfile.file = "${runtimeDir}/nvidia-persistenced.pid";
      };
    };

    providers.services.units.nvidia-persistenced-cleanup = {
      description = "clear the NVIDIA persistence daemon's runtime directory";
      type.shutdown.command = hlib.shell.write "nvidia-persistenced-cleanup" ''
        ${lib.getExe' pkgs.busybox "find"} ${runtimeDir} -mindepth 1 -delete
      '';
    };

    providers.services.tmpfiles.rules = [
      {
        path = runtimeDir;
        type.directory = {
          mode = "0750";
          inherit (cfg) user group;
        };
      }
    ];
  };
}
