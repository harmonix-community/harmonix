# how services.docker runs, as providers.services units
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.docker;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.docker = {
      description = "docker daemon";

      # the logger, and the firewall, which docker adds rules to
      requires = [
        "tmpfiles-setup"
        "network-online"
      ]
      ++ hlib.units.present [
        "syslogd"
        "nftables"
      ];

      # dockerd runs modprobe and the configured extra packages by name
      path = [ pkgs.kmod ] ++ cfg.extraPackages;

      type.service = {
        command = "${cfg.package}/bin/dockerd " + lib.escapeShellArgs cfg.extraArgs;

        # dockerd reloads on SIGHUP
        reload = "${pkgs.busybox}/bin/pkill -HUP -x dockerd";

        # sd_notify where observable, otherwise ready once spawned
        readiness = [
          "notify"
          "fork"
        ];
      };
    };
  };
}
