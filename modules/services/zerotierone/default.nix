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
  imports = [ ./providers.services.nix ];

  options.services.zerotierone = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [zerotierone](${pkgs.zerotierone.meta.homepage}) as a system service.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.zerotierone;
      defaultText = lib.literalExpression "pkgs.zerotierone";
      description = ''
        The package to use for `zerotierone`.
      '';
    };

    stateDir = hlib.options.stateDirOption "zerotier" "/var/lib/zerotier-one" "system";
  };

  config = lib.mkIf cfg.enable {
    boot.kernelModules = [
      "tun"
    ];

    environment.systemPackages = [
      cfg.package
    ];

    # TODO: ${cfg.stateDir}/networks.d/<JOIN> -> managed by linker

  };
}
