{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.sissylog;
  logging = config.providers.logging;

  command = [
    "${cfg.package}/bin/sissylog"
    "%n"
  ];

  usedBy =
    lib.optional (logging.units.backend == "sissylog") "system units"
    ++ lib.mapAttrsToList (name: _: name) (
      lib.filterAttrs (_: u: u.units.backend == "sissylog") logging.users
    );
in
{
  options.services.sissylog = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether system units log to syslog with perp's `sissylog`, each line tagged with the
        unit's name. Sets {option}`providers.logging.units.backend`, which users follow by
        default.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = hlib.packages.perp;
      defaultText = lib.literalMD "perp, from harmonix";
      description = ''
        The package that provides `sissylog`.
      '';
    };

    users = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      example = [ "alice" ];
      description = ''
        Users whose units and sessions log to syslog with `sissylog`, as themselves. Sets their
        {option}`providers.logging.users.<name>.units.backend`. Not needed for users who follow
        the system's backend.
      '';
    };
  };

  options.providers.logging.units.backend = lib.mkOption {
    type = lib.types.enum [ "sissylog" ];
  };

  options.providers.services.users = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, ... }:
        {
          config = lib.mkIf (config.providers.logging.lib.userBackend name == "sissylog") {
            log.command = lib.mkDefault command;
          };
        }
      )
    );
  };

  config = lib.mkMerge [
    {
      providers.logging.users = lib.genAttrs cfg.users (_: {
        units.backend = lib.mkDefault "sissylog";
      });

      assertions = [
        {
          assertion = usedBy == [ ] || logging.syslog.backend != "none";
          message = ''
            sissylog logs to syslog, and providers.logging.syslog.backend is `none`: enable a
            syslog daemon such as services.sysklogd. Used by: ${lib.concatStringsSep ", " usedBy}.
          '';
        }
      ];
    }

    (lib.mkIf cfg.enable {
      providers.logging.units.backend = lib.mkDefault "sissylog";
    })

    (lib.mkIf (logging.units.backend == "sissylog") {
      providers.services.log.command = lib.mkDefault command;
      providers.logging.units.toSyslog = true;
    })
  ];
}
