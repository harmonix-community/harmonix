# Applies kernel variables, as a providers.services unit.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  sysctlConf = pkgs.writeText "60-harmonix.conf" (
    lib.concatStrings (
      lib.mapAttrsToList (
        n: v: lib.optionalString (v != null) "${n}=${if v == false then "0" else toString v}\n"
      ) config.boot.kernel.sysctl
    )
  );
in
{
  config.providers.services.units.sysctl = {
    description = "apply kernel variables";

    # `-e` so a key the kernel lacks does not fail the unit. `-q` so it does not echo the values:
    # if the console hangs up mid-write, sysctl fails with "write error" and the unit's
    # dependants never start.
    type.oneshot.command = "${pkgs.procps}/bin/sysctl -q -e -p ${sysctlConf}";
  };
}
