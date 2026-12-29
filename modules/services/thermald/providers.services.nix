# services.thermald as providers.services units.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.thermald;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.thermald = {
      description = "thermal daemon service";

      requires = [ "tmpfiles-setup" ] ++ hlib.units.present [ "syslogd" ];

      type.service.command = "${lib.getExe cfg.package} " + lib.escapeShellArgs cfg.extraArgs;
    };
  };
}
