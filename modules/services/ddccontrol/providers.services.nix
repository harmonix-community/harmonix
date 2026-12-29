# how services.ddccontrol runs, as providers.services units
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.ddccontrol;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.ddccontrol = {
      description = "control monitor parameters, like brightness, contrast, and other...";

      # the bus, which is how it is reached, and the logger
      requires = [
        "tmpfiles-setup"
      ]
      ++ hlib.units.present [
        "syslogd"
        "dbus"
      ];

      type.service.command = "${pkgs.ddccontrol}/libexec/ddccontrol/ddccontrol_service";
    };
  };
}
