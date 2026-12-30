# perp's options. The backend is in ./providers.services.nix, its initrd in ./initrd.nix.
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
    (lib.mkRenamedOptionModule [ "perp" ] [ "init" "perp" ])
  ];

  options.init.perp.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    example = true;
    description = ''
      Whether to supervise services with perp. Sets {option}`providers.services.backend` to
      `perp` by default. It needs a PID 1 to run under; see {option}`providers.init.backend`.
    '';
  };

  options.init.perp.userSupervisor = hlib.backends.userSupervisorOptions "perp" {
    supervisor = "a `perpd`";
  };

  config = lib.mkMerge [
    (lib.mkIf config.init.perp.enable {
      providers.services.backend = lib.mkDefault "perp";
    })

    (lib.mkIf config.init.perp.userSupervisor.enable {
      providers.services.user.backend = lib.mkDefault "perp";
    })

    {
      providers.services.users = lib.genAttrs config.init.perp.userSupervisor.users (_: {
        backend = lib.mkDefault "perp";
      });
    }
  ];
}
