# sinit's options. Its PID 1 is in ./providers.init.nix.
{
  config,
  lib,
  ...
}:
{
  imports = [
    ../harmonix-rc
    ./providers.init.nix
    (lib.mkRenamedOptionModule [ "sinit" ] [ "init" "sinit" ])
  ];

  options.init.sinit.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    example = true;
    description = ''
      Whether to boot sinit as PID 1. Sets {option}`providers.init.backend` to `sinit`, and
      {option}`providers.services.backend` to `harmonix-rc`, by default.
    '';
  };

  config = lib.mkIf config.init.sinit.enable {
    providers.init.backend = lib.mkDefault "sinit";
    # below mkDefault, so another service manager's `enable` wins
    providers.services.backend = lib.mkOverride 1100 "harmonix-rc";
  };
}
