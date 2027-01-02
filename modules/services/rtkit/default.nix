{
  config,
  pkgs,
  lib,
  modules,
  hlib,
  ...
}:
let
  cfg = config.services.rtkit;
in
{
  imports = [
    ./providers.services.nix
    modules.polkit
  ];

  options.services.rtkit = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [rtkit](${pkgs.rtkit.meta.homepage}) as a system service.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.rtkit;
      defaultText = lib.literalExpression "pkgs.rtkit";
      description = ''
        The package to use for `rtkit`.
      '';
    };

    debug = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable debug logging.
      '';
    };

    extraGroups = hlib.options.polkitGroupsOption;
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ cfg.package ];

    services.dbus.packages = [ cfg.package ];

    services.polkit.enable = true;
    services.polkit.extraConfig = hlib.services.polkitGroupsRule "org.freedesktop.RealtimeKit1." cfg.extraGroups;

    users.users.rtkit = {
      isSystemUser = true;
      group = "rtkit";
      description = "RealtimeKit daemon";
    };

    users.groups.rtkit = { };
  };
}
