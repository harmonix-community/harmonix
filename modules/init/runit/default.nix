# runit's options. The backend is in ./providers.services.nix, its initrd in ./initrd.nix.
{
  config,
  lib,
  hlib,
  ...
}:
{
  imports = [
    ../runit-init
    ./providers.services.nix
    ./initrd.nix
    (lib.mkRenamedOptionModule [ "runit" ] [ "init" "runit" ])
  ];

  options.init.runit.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    example = true;
    description = ''
      Whether to supervise services with runit's `runsvdir`. Sets
      {option}`providers.services.backend` to `runit` by default. It runs under
      {option}`providers.init.backend`, which defaults to `runit-init`.
    '';
  };

  options.init.runit.userSupervisor = hlib.backends.userSupervisorOptions "runit" {
    supervisor = "a `runsvdir`";
  };

  config = lib.mkMerge [
    (lib.mkIf config.init.runit.enable {
      providers.services.backend = lib.mkDefault "runit";
    })

    (lib.mkIf config.init.runit.userSupervisor.enable {
      providers.services.user.backend = lib.mkDefault "runit";
    })

    {
      providers.services.users = lib.genAttrs config.init.runit.userSupervisor.users (_: {
        backend = lib.mkDefault "runit";
      });
    }
  ];
}
