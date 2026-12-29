# services.tzupdate as providers.services units.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.tzupdate;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.tzupdate = {
      description = "timezone update service";

      # the network, which it asks where it is, and the logger
      requires = [
        "tmpfiles-setup"
        "network-online"
      ]
      ++ hlib.units.present [
        "syslogd"
      ];

      type.oneshot.command = "${cfg.package}/bin/tzupdate -z ${pkgs.tzdata}/share/zoneinfo -d /dev/null";

      environment = {
        RUST_LOG = lib.mkIf cfg.debug "debug";
      };
    };
  };
}
