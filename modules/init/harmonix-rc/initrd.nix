# harmonix-rc in the initrd, under harmonix-initrd.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.providers.services.initrd;
  rc = import ./tree.nix { inherit pkgs lib hlib; };
in
{
  options.providers.services.initrd.backend = lib.mkOption {
    type = with lib.types; nullOr (enum [ "harmonix-rc" ]);
  };

  # not only with the initrd enabled: the units' type reads the readiness
  config = lib.mkIf (cfg.backend == "harmonix-rc") {
    providers.services.initrd = {
      inherit (rc.initrdHostedFor cfg) child stop;
      features.native.readiness = rc.nativeFeatures.readiness;
      features.emulated.readiness = rc.emulatedReadiness;
    };
  };
}
