{
  config,
  pkgs,
  lib,
  modules,
  hlib,
  ...
}:
let
  cfg = config.services.fprintd;
in
{
  imports = [
    ./providers.services.nix
    modules.polkit
  ];

  options.services.fprintd = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [fprintd](${pkgs.fprintd.meta.homepage}) as a system service.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.fprintd;
      defaultText = lib.literalExpression "pkgs.fprintd";
      description = ''
        The package to use for `fprintd`.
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
    services.polkit.extraConfig = hlib.services.polkitGroupsRule "net.reactivated.fprint.device." cfg.extraGroups;

  };
}
