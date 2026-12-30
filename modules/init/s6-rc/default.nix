# s6-rc's options. The backend is in ./providers.services.nix, its initrd in ./initrd.nix.
{
  config,
  lib,
  hlib,
  ...
}:
{
  imports = [
    ../s6-linux-init
    ./providers.services.nix
    ./initrd.nix
    (lib.mkRenamedOptionModule [ "s6-rc" ] [ "init" "s6-rc" ])
  ];

  options.init.s6-rc.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    example = true;
    description = ''
      Whether to supervise services with `s6-rc`. Sets {option}`providers.services.backend` to
      `s6-rc` by default. It runs under {option}`providers.init.backend`, which defaults to
      `s6-linux-init`.
    '';
  };

  options.init.s6-rc.userSupervisor = hlib.backends.userSupervisorOptions "s6-rc" {
    supervisor = "an `s6-svscan`";
  };

  config = lib.mkMerge [
    (lib.mkIf config.init.s6-rc.enable {
      providers.services.backend = lib.mkDefault "s6-rc";
    })

    (lib.mkIf config.init.s6-rc.userSupervisor.enable {
      providers.services.user.backend = lib.mkDefault "s6-rc";
    })

    {
      providers.services.users = lib.genAttrs config.init.s6-rc.userSupervisor.users (_: {
        backend = lib.mkDefault "s6-rc";
      });
    }
  ];
}
