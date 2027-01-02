# A providers.services implementation backed by harmonix-rc (pkgs/harmonix/crates/rc). It is not
# PID 1: it runs under a minimal init chosen with providers.init.backend, such as sinit or nxinit.
#
# No notify or pidfile readiness, no start/stop timeouts.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.providers.services;

  rc = import ./tree.nix { inherit pkgs lib hlib; };
in
{
  options.providers.services = {
    backend = lib.mkOption {
      type = lib.types.enum [ "harmonix-rc" ];
    };

    # it has a per-user mode: `user.implementations.harmonix-rc` below
    user.backend = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum [ "harmonix-rc" ]);
    };
  };

  config = lib.mkMerge [
    {
      providers.services.user.implementations.harmonix-rc = rc.userImplementationFor cfg.user.trees;

      providers.services.units = hlib.backends.userRootUnits "service directory" (
        cfg.user.usersOf "harmonix-rc"
      );
    }

    (lib.mkIf (cfg.backend == "harmonix-rc") {
      providers.services.features = {
        native = rc.nativeFeatures;
        emulated.readiness = rc.emulatedReadiness;

        # harmonix's wrapper places the unit; the respawn loop kills its cgroup after it exits
        emulated.cgroups = true;
      };

      providers.services.pid1.hosted = rc.hostedFor cfg;

      # unit states for initctl
      providers.services.ctl.status = rc.statusFor cfg;

      providers.services.switch = rc.switchFor cfg;
    })
  ];
}
