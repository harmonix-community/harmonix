# services.radarr as providers.services units.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.radarr;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.radarr = {
      inherit (cfg) user group;

      description = "radarr";

      # the network, the logger, and the firewall where there is one
      requires = [
        "tmpfiles-setup"
        "network-online"
      ]
      ++ hlib.units.present [
        "syslogd"
        "nftables"
      ];

      type.service.command = "${lib.getExe cfg.package} -nobrowser -data=${cfg.dataDir}";

      environment = hlib.services.servarrEnv "RADARR" cfg.settings;
    };

    providers.services.tmpfiles.rules = lib.optionals (cfg.dataDir == "/var/lib/radarr") [
      {
        path = cfg.dataDir;
        type.directory = {
          mode = "0750";
          inherit (cfg) user group;
        };
      }
    ];
  };
}
