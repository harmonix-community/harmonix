# services.networkmanager as providers.services units
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.networkmanager;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.network-manager = {
      description = "network manager service";

      # wpa_supplicant too, so it is on the bus before NetworkManager looks for it
      requires = [
        "tmpfiles-setup"
      ]
      ++ hlib.units.present [
        "dbus"
        "syslogd"
        "nftables"
        "wpa_supplicant"
        "polkit"
      ];

      # the config's source, so a change reloads the daemon
      type.service.reloadTriggers = [ cfg.configFile ];

      type.service = {
        command = "${cfg.package}/bin/NetworkManager -n";

        # SIGHUP rereads the configuration without taking interfaces down
        reload = "${lib.getExe' pkgs.busybox "pkill"} -HUP -x NetworkManager";
      };
    };
  };
}
