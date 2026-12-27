{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.jellyfin;
in
{
  imports = [ ./providers.services.nix ];

  options.services.jellyfin = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [jellyfin](${pkgs.jellyfin.meta.homepage}) as a system service.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.jellyfin;
      defaultText = lib.literalExpression "pkgs.jellyfin";
      description = ''
        The package to use for `jellyfin`.
      '';
    };

    dataDir = hlib.options.stateDirOption "jellyfin" "/var/lib/jellyfin" "system";

    inherit (hlib.options.accountOptions "jellyfin" "jellyfin") user group;
  };

  config = lib.mkIf cfg.enable {
    users.groups = lib.optionalAttrs (cfg.group == "jellyfin") {
      jellyfin = { };
    };
  };
}
