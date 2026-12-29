{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.nzbget;
  logDir = "/var/log/nzbget";
  configFile = "${cfg.stateDir}/nzbget.conf";
in
{
  imports = [ ./providers.services.nix ];

  options.services.nzbget = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [nzbget](${pkgs.nzbget.meta.homepage}) as a system service.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.nzbget;
      defaultText = lib.literalExpression "pkgs.nzbget";
      description = ''
        The package to use for `nzbget`.
      '';
    };

    inherit (hlib.options.accountOptions "nzbget" "nzbget") user group;

    stateDir = hlib.options.stateDirOption "nzbget" "/var/lib/nzbget" "service";

    settings = lib.mkOption {
      type =
        with lib.types;
        attrsOf (oneOf [
          bool
          int
          str
        ]);
      default = { };
      description = ''
        `nzbget` configuration. See [upstream documentation](https://nzbget.com/documentation/command-line-reference)
        for additional details.
      '';
      example = {
        MainDir = "/data";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    services.nzbget.settings = {
      MainDir = cfg.stateDir;

      # allows nzbget to run as a "simple" service
      OutputMode = "loggable";

      # use builtin nzbget logging
      LogFile = "${logDir}/nzbget.log";
      WriteLog = "rotate";
      ErrorTarget = "log";
      WarningTarget = "log";
      InfoTarget = "log";
      DetailTarget = "log";

      # required paths
      ConfigTemplate = "${cfg.package}/share/nzbget/nzbget.conf";
      WebDir = "${cfg.package}/share/nzbget/webui";
      SevenZipCmd = lib.getExe pkgs.p7zip;
      UnrarCmd = lib.getExe pkgs.unrar;

      # nixos handles package updates
      UpdateCheck = "none";
    };

    users = hlib.services.accountFor "nzbget" cfg {
      user = {
        home = cfg.stateDir;
        uid = config.ids.uids.nzbget;
      };
      group = {
        gid = config.ids.gids.nzbget;
      };
    };

  };
}
