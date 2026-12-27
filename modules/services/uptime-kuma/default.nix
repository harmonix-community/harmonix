{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.uptime-kuma;
  format = pkgs.formats.keyValue { };
in
{
  imports = [ ./providers.services.nix ];

  options.services.uptime-kuma = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [uptime-kuma](${pkgs.uptime-kuma.meta.homepage}) as a system service.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.uptime-kuma;
      defaultText = lib.literalExpression "pkgs.uptime-kuma";
      description = ''
        The package to use for `uptime-kuma`.
      '';
    };

    settings = lib.mkOption {
      type = lib.types.submodule {
        freeformType = format.type;

        options = {
          DATA_DIR = lib.mkOption {
            type = lib.types.str;
            default = "/var/lib/uptime-kuma";
            description = ''
              Set the directory where the data should be stored.
            '';
          };

          HOST = lib.mkOption {
            type = lib.types.str;
            default = "127.0.0.1";
            description = ''
              Host to bind to, could be an ip.
            '';
          };

          PORT = lib.mkOption {
            type = lib.types.port;
            default = 3001;
            description = ''
              Port to listen to.
            '';
          };
        };
      };
      default = { };
      description = ''
        `uptime-kuma` configuration. See [upstream documentation](https://github.com/louislam/uptime-kuma/wiki/Environment-Variables#server-environment-variables)
        for additional details.
      '';
    };

    inherit (hlib.options.accountOptions "uptime-kuma" "uptime-kuma") user group;
  };

  config = lib.mkIf cfg.enable {
    services.uptime-kuma.settings = {
      NODE_ENV = "production";
    };

    users = hlib.services.accountFor "uptime-kuma" cfg { };

  };
}
