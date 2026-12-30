# dinit's options. The backend is in ./providers.services.nix, its initrd in ./initrd.nix.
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
    ./initrd.nix
    (lib.mkRenamedOptionModule [ "dinit" ] [ "init" "dinit" ])
  ];

  options.init.dinit.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    example = true;
    description = ''
      Whether to boot dinit as PID 1. Sets {option}`providers.services.backend` to `dinit` by
      default.
    '';
  };

  options.init.dinit.package = lib.mkOption {
    type = lib.types.package;
    default = pkgs.dinit;
    defaultText = lib.literalExpression "pkgs.dinit";
    description = ''
      The dinit package to use.
    '';
  };

  options.init.dinit.userSupervisor = hlib.backends.userSupervisorOptions "dinit" {
    supervisor = "a dinit";
  };

  config = lib.mkMerge [
    (lib.mkIf config.init.dinit.enable {
      providers.services.backend = lib.mkDefault "dinit";
    })

    (lib.mkIf config.init.dinit.userSupervisor.enable {
      providers.services.user.backend = lib.mkDefault "dinit";
    })

    {
      providers.services.users = lib.genAttrs config.init.dinit.userSupervisor.users (_: {
        backend = lib.mkDefault "dinit";
      });
    }
  ];
}
