# nxinit's options. Its PID 1 is in ./providers.init.nix.
{
  config,
  lib,
  ...
}:
{
  imports = [
    ../harmonix-rc
    ./providers.init.nix
    (lib.mkRenamedOptionModule [ "nxinit" ] [ "init" "nxinit" ])
  ];

  options.init.nxinit.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    example = true;
    description = ''
      Whether to boot nxinit as PID 1. Sets {option}`providers.init.backend` to `nxinit`, and
      {option}`providers.services.backend` to `harmonix-rc`, by default.
    '';
  };

  config = lib.mkIf config.init.nxinit.enable {
    providers.init.backend = lib.mkDefault "nxinit";
    # below mkDefault, so another service manager's `enable` wins
    providers.services.backend = lib.mkOverride 1100 "harmonix-rc";
  };
}
