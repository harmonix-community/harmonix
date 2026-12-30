# systemd's options. The backend is in ./providers.services.nix.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
{
  imports = [
    ./providers.services.nix
    ../harmonix-rc/initrd.nix
    (lib.mkRenamedOptionModule [ "systemd" ] [ "init" "systemd" ])
  ];

  options.init.systemd = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      example = true;
      description = ''
        Whether to boot systemd as PID 1, supervising {option}`providers.services` units.

        Only those units: harmonix keeps its own device manager, elogind, dbus, logger and
        tmpfiles.

        Sets {option}`providers.services.backend` to `systemd` by default.
      '';
    };

    standardOutput = lib.mkOption {
      type = lib.types.str;
      default = "file:/dev/kmsg";
      example = "null";
      description = ''
        `StandardOutput=` and `StandardError=` for generated units, when they have no logger.

        Defaults to the kernel log (read with `dmesg`), written directly: systemd's own `kmsg`
        goes through journald, which is not there. Output is subject to the kernel's rate
        limit. Any value {manpage}`systemd.exec(5)` accepts works, e.g. `null` to discard.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.systemd;
      defaultText = lib.literalExpression "pkgs.systemd";
      description = ''
        The systemd package. Only `systemctl` and some inspection tools are installed from it.
      '';
    };

    userSupervisor =
      let
        requires = "Requires {option}`init.systemd.enable` and {option}`services.polkit.enable`.";
      in
      hlib.backends.userSupervisorOptions "systemd" {
        supervisor = "a `systemd --user`";
        enableNote = requires;
        usersNote = requires;
      };
  };

  config = lib.mkMerge [
    (lib.mkIf config.init.systemd.enable {
      providers.services.backend = lib.mkDefault "systemd";
    })

    (lib.mkIf config.init.systemd.userSupervisor.enable {
      providers.services.user.backend = lib.mkDefault "systemd";
    })

    {
      providers.services.users = lib.genAttrs config.init.systemd.userSupervisor.users (_: {
        backend = lib.mkDefault "systemd";
      });
    }
  ];
}
