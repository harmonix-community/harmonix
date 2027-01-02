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

  userSupervisorFor = rc.userSupervisorFor cfg.user.trees;
in
{
  options.providers.services = {
    backend = lib.mkOption {
      type = lib.types.enum [ "harmonix-rc" ];
    };

    # it has a per-user mode, for the users whose backend it is
    user.backend = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum [ "harmonix-rc" ]);
    };
    users = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, config, ... }:
          {
            config = lib.mkIf (config.backend == "harmonix-rc") {
              supervisor = userSupervisorFor name;
            };
          }
        )
      );
    };
  };

  config = lib.mkMerge [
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
