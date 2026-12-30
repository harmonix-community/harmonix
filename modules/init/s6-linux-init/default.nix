# s6-linux-init's options. Its PID 1 is in ./providers.init.nix, its init directory in ./tree.nix.
{
  config,
  lib,
  hlib,
  ...
}:
{
  imports = [
    ../harmonix-rc
    ./providers.init.nix
  ];

  options.init.s6-linux-init = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      example = true;
      description = ''
        Whether to boot s6-linux-init as PID 1, running the service manager from its rc.init.
        Sets {option}`providers.init.backend` to `s6-linux-init`, and
        {option}`providers.services.backend` to `harmonix-rc`, by default.
      '';
    };

    rcInit = lib.mkOption {
      type = lib.types.str;
      internal = true;
      default = hlib.hosted.hosted.child;
      description = "Command rc.init runs once s6-svscan is up.";
    };

    rcShutdown = lib.mkOption {
      type = lib.types.str;
      internal = true;
      default = hlib.hosted.hosted.stop;
      description = "Command rc.shutdown runs before s6-linux-init ends every process.";
    };
  };

  config = lib.mkIf config.init.s6-linux-init.enable {
    providers.init.backend = lib.mkDefault "s6-linux-init";
    # below mkDefault, so another service manager's `enable` wins
    providers.services.backend = lib.mkOverride 1100 "harmonix-rc";
  };
}
