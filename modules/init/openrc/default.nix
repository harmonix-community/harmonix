# OpenRC's options. The backend is in ./providers.services.nix, its initrd in ./initrd.nix.
{
  config,
  lib,
  hlib,
  ...
}:
{
  imports = [
    ./providers.services.nix
    ./initrd.nix
    (lib.mkRenamedOptionModule [ "openrc" ] [ "init" "openrc" ])
  ];

  options.init.openrc = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      example = true;
      description = ''
        Whether to boot OpenRC, through `openrc-init` as PID 1. Sets
        {option}`providers.services.backend` to `openrc` by default.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = hlib.packages.openrc;
      defaultText = lib.literalExpression "pkgs.callPackage ../../../pkgs/openrc { }";
      description = ''
        The OpenRC package to use.
      '';
    };

    userSupervisor = hlib.backends.userSupervisorOptions "openrc" {
      supervisor = "`openrc --user`";
      enableNote = ''
        The session links {file}`$XDG_CONFIG_HOME/rc` (by default {file}`~/.config/rc`) to the
        user's generated tree, replacing whatever is there. Works with any PID 1, independent of
        {option}`init.openrc.enable`.
      '';
    };
  };

  config = lib.mkMerge [
    (lib.mkIf config.init.openrc.enable {
      providers.services.backend = lib.mkDefault "openrc";
    })

    (lib.mkIf config.init.openrc.userSupervisor.enable {
      providers.services.user.backend = lib.mkDefault "openrc";
    })

    {
      providers.services.users = lib.genAttrs config.init.openrc.userSupervisor.users (_: {
        backend = lib.mkDefault "openrc";
      });
    }
  ];
}
