# services.sonarr as providers.services units.
{ hlib }:
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.sonarr;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.sonarr = {
      inherit (cfg) user group;

      description = "sonarr";

      # the network, the logger, and the firewall where there is one
      requires = [
        "tmpfiles-setup"
        "network-online"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "nftables"
      ];

      type.service.command = "${lib.getExe cfg.package} -nobrowser -data=${cfg.dataDir}";

      environment = hlib.servarrEnv "SONARR" cfg.settings;
    };

    providers.services.tmpfiles.rules = lib.optionals (cfg.dataDir == "/var/lib/sonarr") [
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
