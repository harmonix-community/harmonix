# Applies kernel variables, as a providers.services unit.
{ hlib }:
{
  config,
  pkgs,
  lib,
  ...
}:
let
  # generated here, not read back from `environment.etc` (see below)
  sysctlConf = pkgs.writeText "60-harmonix.conf" (
    lib.concatStrings (
      lib.mapAttrsToList (
        n: v: lib.optionalString (v != null) "${n}=${if v == false then "0" else toString v}\n"
      ) config.boot.kernel.sysctl
    )
  );
in
{
  config = {
    environment.etc."sysctl.d/60-harmonix.conf".source = sysctlConf;

    providers.services.units.sysctl = {
      description = "apply kernel variables";

      # no requires; daemons that read a value it sets require this unit

      # The generated file, not `environment.etc`, where most backends put the unit itself
      # (infinite recursion). `-e` so a key the kernel lacks does not fail the unit. `-q` so
      # it does not echo the values: if the console hangs up mid-write, sysctl fails with
      # "write error" and the unit's dependants never start.
      type.oneshot.command = "${pkgs.procps}/bin/sysctl -q -e -p ${sysctlConf}";
    };
  };
}
