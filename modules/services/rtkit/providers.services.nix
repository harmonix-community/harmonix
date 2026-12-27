# services.rtkit as providers.services units.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.rtkit;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.rtkit-daemon = {
      description = "RealtimeKit scheduling policy service";

      # polkit, which it asks about clients, and the bus it is reached over
      requires = [
        "polkit"
      ]
      ++ hlib.units.present [
        "dbus"
        "syslogd"
      ];

      type.service.command =
        "${cfg.package}/libexec/rtkit-daemon" + lib.optionalString cfg.debug " --debug";
    };
  };
}
