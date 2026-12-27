{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.nvidia-persistenced;

  runtimeDir = "/var/run/nvidia-persistenced";
in
{
  imports = [ ./providers.services.nix ];

  options.services.nvidia-persistenced = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [nvidia-persistenced](https://docs.nvidia.com/deploy/driver-persistence/persistence-daemon.html) as a system service.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = config.hardware.nvidia.package.persistenced;
      defaultText = lib.literalExpression "config.hardware.nvidia.package.persistenced";
      description = ''
        The package to use for `nvidia-persistenced`.
      '';
    };

    debug = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable debug logging.
      '';
    };

    extraArgs = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      description = ''
        Additional arguments to pass to `nvidia-persistenced`. See {manpage}`nvidia-persistenced(1)`
        for additional details.
      '';
    };

    inherit (hlib.options.accountOptions "nvidia-persistenced" "nvidia-persistenced") user group;
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.hardware.nvidia.enable or false;
        message = "The services.nvidia-persistenced module requires the hardware.nvidia module. Please set hardware.nvidia.enable to true.";
      }
    ];

    services.nvidia-persistenced.extraArgs = lib.optionals cfg.debug [ "--verbose" ];

    environment.systemPackages = [ cfg.package ];

    users = hlib.services.accountFor "nvidia-persistenced" cfg { };

  };
}
