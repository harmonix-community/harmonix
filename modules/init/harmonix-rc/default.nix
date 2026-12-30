# harmonix-rc's options. The backend is in ./providers.services.nix, its initrd in ./initrd.nix.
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
    (lib.mkRenamedOptionModule [ "harmonix-rc" ] [ "init" "harmonix-rc" ])
  ];

  options.init.harmonix-rc.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    example = true;
    description = ''
      Whether to supervise services with harmonix-rc. Sets {option}`providers.services.backend` to
      `harmonix-rc` by default. It needs a PID 1 to run under; see {option}`providers.init.backend`.
    '';
  };

  options.init.harmonix-rc.userSupervisor = hlib.backends.userSupervisorOptions "harmonix-rc" {
    supervisor = "a harmonix-rc";
  };

  config = lib.mkMerge [
    (lib.mkIf config.init.harmonix-rc.enable {
      providers.services.backend = lib.mkDefault "harmonix-rc";
    })

    (lib.mkIf config.init.harmonix-rc.userSupervisor.enable {
      providers.services.user.backend = lib.mkDefault "harmonix-rc";
    })

    {
      providers.services.users = lib.genAttrs config.init.harmonix-rc.userSupervisor.users (_: {
        backend = lib.mkDefault "harmonix-rc";
      });
    }
  ];
}
