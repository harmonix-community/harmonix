# services.illum as providers.services units
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.illum;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.illum = {
      description = "backlight adjustment service";

      requires = [ "tmpfiles-setup" ] ++ hlib.units.present [ "syslogd" ];

      type.service.command = lib.getExe cfg.package;
    };
  };
}
