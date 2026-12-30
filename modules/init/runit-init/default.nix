# runit-init's options. Its PID 1 is in ./providers.init.nix.
{
  config,
  lib,
  ...
}:
{
  imports = [
    ../harmonix-rc
    ./providers.init.nix
  ];

  options.init.runit-init.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    example = true;
    description = ''
      Whether to boot runit as PID 1, running the service manager as its stage 2. Sets
      {option}`providers.init.backend` to `runit-init`, and
      {option}`providers.services.backend` to `harmonix-rc`, by default.
    '';
  };

  config = lib.mkIf config.init.runit-init.enable {
    providers.init.backend = lib.mkDefault "runit-init";
    # below mkDefault, so another service manager's `enable` wins
    providers.services.backend = lib.mkOverride 1100 "harmonix-rc";
  };
}
