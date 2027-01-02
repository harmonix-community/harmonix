{
  config,
  options,
  lib,
  ...
}:
let
  cfg = config.providers.logging;
in
{
  options.providers.logging = {
    syslog.backend = lib.mkOption {
      type = lib.types.enum [ "none" ];
      default = "none";
      description = ''
        The module that owns `/dev/log`. It provides the `syslogd` unit, ready once `/dev/log`
        accepts messages.
      '';
    };

    units = {
      backend = lib.mkOption {
        type = lib.types.enum [ "none" ];
        default = "none";
        description = ''
          The module that logs system units' output: it sets
          {option}`providers.services.log.command`. Users follow it unless
          {option}`providers.logging.users.<name>.units.backend` says otherwise.
        '';
      };

      toSyslog = lib.mkOption {
        type = lib.types.bool;
        default = false;
        internal = true;
        description = ''
          Whether system units log to syslog. Set by the backend. A syslog daemon that prints its
          messages must not log its own output then, or each message comes back to it.
        '';
      };
    };

    users = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options.units.backend = lib.mkOption {
            inherit (options.providers.logging.units.backend) type;
            default = cfg.units.backend;
            defaultText = lib.literalExpression "config.providers.logging.units.backend";
            description = ''
              The module that logs this user's units and sessions, as this user: it sets
              {option}`providers.services.users.<name>.log.command`.
            '';
          };
        }
      );
      default = { };
      description = ''
        Per-user logging. A user without an entry follows
        {option}`providers.logging.units.backend`.
      '';
    };

    lib.userBackend = lib.mkOption {
      type = lib.types.functionTo lib.types.str;
      readOnly = true;
      internal = true;
      default = name: (cfg.users.${name} or cfg).units.backend;
      description = "The module that logs a user's units and sessions, by the user's name.";
    };
  };

  config.assertions = [
    {
      assertion = cfg.syslog.backend == "none" || config.providers.services.units ? syslogd;
      message = ''
        providers.logging.syslog.backend is `${cfg.syslog.backend}`, which defines no `syslogd`
        unit.
      '';
    }
  ];
}
