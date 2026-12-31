# services.php-fpm as providers.services units
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.php-fpm;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.php-fpm = {
      description = "php fastcgi process manager";

      # the logger, and the firewall, if any
      requires = [
        "tmpfiles-setup"
      ]
      ++ hlib.units.present [
        "syslogd"
        "nftables"
      ];

      type.service = {
        command = "${cfg.package}/bin/php-fpm -y ${cfg.configFile}";

        # notify where the backend supports it
        readiness = [
          "notify"
          "fork"
        ];

        # USR2 gracefully reloads the workers; it must go to the master process
        reload = "${lib.getExe' pkgs.busybox "pkill"} -USR2 -f '^php-fpm: master process'";
      };
    };

    providers.services.tmpfiles.rules = [
      {
        type = "directory";
        path = "/run/php-fpm";
      }
    ];
  };
}
