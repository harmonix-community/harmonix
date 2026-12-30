{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.sessiond-uaccess;

  configFile = pkgs.writeTextDir "00-nixos.lua" cfg.extraConfig;

  udevApi = config.providers.devices.libudev;
in
{
  imports = [
    ./providers.services.nix
    ../sessiond
  ];

  options.services.sessiond-uaccess = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [sessiond](${pkgs.sessiond-uaccess.meta.homepage}) as a system service.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.sessiond-uaccess.override (
        lib.optionalAttrs (udevApi != null) {
          udev = udevApi;
        }
      );
      defaultText = lib.literalExpression "pkgs.sessiond-uaccess";
      description = ''
        The package to use for `sessiond-uaccess`.
      '';
    };

    debug = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable debug logging.
      '';
    };

    extraConfig = lib.mkOption {
      type = lib.types.lines;
      default = "";
      example = ''
        device {
          access = "rw",
          match = function(dev)
            return dev.subsystem == "backlight"
          end,
        }
      '';
      description = ''
        Additional `lua` rules loaded after the packaged `sessiond-uaccess` rules. See [upstream documentation](https://r0chd.tngl.io/sessiond/clients/client-uaccess.html)
        for additional details.
      '';
    };

    configFile = hlib.options.configFileOption configFile;
  };

  config = lib.mkIf cfg.enable {
    # it needs sessiond's sessions over the bus
    services.sessiond.enable = true;

  };
}
