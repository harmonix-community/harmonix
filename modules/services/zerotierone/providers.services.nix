# services.zerotierone as providers.services units.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.zerotierone;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.zerotierone = {
      description = "zerotier one";

      # the network, its state, the logger, and the firewall
      requires = [
        "tmpfiles-setup"
        "network-online"
      ]
      ++ hlib.units.present [
        "syslogd"
        "nftables"
      ];

      type.service.command = "${cfg.package}/bin/zerotier-one ${cfg.stateDir}";
    };

    providers.services.tmpfiles.rules = lib.optionals (cfg.stateDir == "/var/lib/zerotier-one") [
      {
        type = "directory";
        path = cfg.stateDir;
      }
    ];
  };
}
