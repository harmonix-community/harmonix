{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.s6-log;

  s6-log = lib.getExe' cfg.package "s6-log";

  # As root, it hands the unit's directory to the log account and drops to it. A unit whose
  # service manager runs its logger as the unit's own user gets s6-log as that user.
  systemLogger = hlib.shell.write "s6-log-unit" ''
    dir=${lib.escapeShellArg cfg.directory}/"$1"
    if [ "$(${pkgs.busybox}/bin/id -u)" = 0 ]; then
      ${pkgs.busybox}/bin/mkdir -p "$dir"
      ${pkgs.busybox}/bin/chown -R log:log "$dir"
      exec ${lib.getExe' cfg.package "s6-setuidgid"} log ${s6-log} ${lib.escapeShellArgs cfg.script} "$dir"
    fi
    exec ${s6-log} ${lib.escapeShellArgs cfg.script} "$dir"
  '';

  userLogger =
    name:
    let
      dir = "${config.users.users.${name}.home}/${cfg.userDirectory}";
    in
    hlib.shell.write "s6-log-${name}" ''
      ${pkgs.busybox}/bin/mkdir -p ${lib.escapeShellArg dir}
      exec ${s6-log} ${lib.escapeShellArgs cfg.script} ${lib.escapeShellArg dir}/"$1"
    '';
in
{
  options.services.s6-log = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether system units log with [s6-log](https://skarnet.org/software/s6/s6-log.html),
        each to its own directory under {option}`services.s6-log.directory`. Sets
        {option}`providers.logging.units.backend`, which users follow by default.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = hlib.packages.s6.s6;
      defaultText = lib.literalExpression "(pkgs.callPackage ../../../pkgs/s6 { }).s6";
      description = ''
        The package to use for `s6-log`.
      '';
    };

    script = lib.mkOption {
      type = with lib.types; listOf str;
      default = [
        "T"
        "s1000000"
        "n20"
      ];
      example = [
        "t"
        "s4000000"
        "n5"
      ];
      description = ''
        The `s6-log` directives before the log directory. The default adds ISO 8601 timestamps
        and keeps 20 files of up to 1 MB each per log. See
        [s6-log](https://skarnet.org/software/s6/s6-log.html).
      '';
    };

    directory = lib.mkOption {
      type = lib.types.str;
      default = "/var/log";
      description = ''
        Where each system unit's log directory goes, as `<directory>/<unit>`. They belong to the
        `log` account, which `s6-log` runs as.
      '';
    };

    users = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      example = [ "alice" ];
      description = ''
        Users whose units and sessions log with `s6-log`, as themselves, to
        `<home>/<userDirectory>/<name>`: a unit's name, or the session launcher's `--log` name.
        Sets their {option}`providers.logging.users.<name>.units.backend`. Not needed for users
        who follow the system's backend.
      '';
    };

    userDirectory = lib.mkOption {
      type = lib.types.str;
      default = ".local/state/log";
      description = ''
        Where users whose backend is `s6-log` log, relative to their home.
      '';
    };
  };

  options.providers.logging.units.backend = lib.mkOption {
    type = lib.types.enum [ "s6-log" ];
  };

  options.providers.services.users = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, ... }:
        {
          config = lib.mkIf (config.providers.logging.lib.userBackend name == "s6-log") {
            log.command = lib.mkDefault [
              "${userLogger name}"
              "%n"
            ];
          };
        }
      )
    );
  };

  config = lib.mkMerge [
    {
      providers.logging.users = lib.genAttrs cfg.users (_: {
        units.backend = lib.mkDefault "s6-log";
      });
    }

    (lib.mkIf cfg.enable {
      providers.logging.units.backend = lib.mkDefault "s6-log";
    })

    (lib.mkIf (config.providers.logging.units.backend == "s6-log") {
      providers.services.log.command = lib.mkDefault [
        "${systemLogger}"
        "%n"
      ];

      users.users.log = {
        description = "logging";
        group = "log";
        home = "/var/empty";
        isSystemUser = true;
      };

      users.groups.log = { };
    })
  ];
}
