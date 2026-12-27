# services.upower as providers.services units.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.upower;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.upower = {
      description = "daemon for power management";

      # the bus it is reached over, and the logger
      requires = [
        "tmpfiles-setup"
      ]
      ++ hlib.units.present [
        "syslogd"
        "dbus"
        "polkit"
      ];

      type.service.command = "${cfg.package}/libexec/upowerd";
    };
  };
}
