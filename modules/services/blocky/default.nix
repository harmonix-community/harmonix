{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.blocky;

  format = pkgs.formats.yaml { };
  configFile = format.generate "config.yaml" cfg.settings;
in
{
  imports = [ ./providers.services.nix ];

  options.services.blocky = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [blocky](${pkgs.blocky.meta.homepage}) as a system service.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.blocky;
      defaultText = lib.literalExpression "pkgs.blocky";
      description = ''
        The package to use for `blocky`.
      '';
    };

    debug = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable debug logging.
      '';
    };

    inherit (hlib.options.accountOptions "blocky" "blocky") user group;

    settings = lib.mkOption {
      inherit (format) type;
      default = { };
      description = ''
        `blocky` configuration. See [upstream documentation](https://0xerr0r.github.io/blocky/configuration)
        for additional details.
      '';
    };

    configFile = hlib.options.configFileOption configFile;
  };

  config = lib.mkIf cfg.enable {
    services.blocky.settings = {
      log = {
        level = lib.mkIf cfg.debug "debug";
        timestamp = false;
      };

      queryLog.type = lib.mkDefault "none";
    };

    users = hlib.services.accountFor "blocky" cfg {
      user = {
        isSystemUser = true;
      };
    };
  };
}
