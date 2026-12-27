{ hlib }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.power-profiles-daemon;
in
{
  imports = map hlib.load [ ./providers.services.nix ];

  options.services.power-profiles-daemon = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [power-profiles-daemon](${pkgs.power-profiles-daemon.meta.homepage}) as a system service.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = config.providers.devices.lib.withLibudev pkgs.power-profiles-daemon;
      defaultText = lib.literalExpression "pkgs.power-profiles-daemon";
      description = ''
        The package to use for `power-profiles-daemon`.
      '';
    };

    extraGroups = hlib.polkitGroupsOption;
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ cfg.package ];

    services.dbus.enable = true;
    services.dbus.packages = [ cfg.package ];
    providers.devices.rules.packages = [ cfg.package ];

    services.polkit.enable = true;
    services.polkit.extraConfig = hlib.polkitGroupsRule "org.freedesktop.UPower.PowerProfiles." cfg.extraGroups;

  };
}
