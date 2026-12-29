# providers.services units: what a unit is, and which exist.
{
  lib,
  config,
  hlib,
  ...
}:
let
  inherit (config.providers.services) units;
in
{
  # A providers.services unit's (or tmpfiles rule's) kind: the one attribute of its `type`.
  kindOf = unit: lib.head (lib.attrNames unit.type);
  variantOf = unit: unit.type.${hlib.units.kindOf unit};
  # a service's readiness kind
  readinessOf = unit: lib.head (lib.attrNames (hlib.units.variantOf unit).readiness);
  # the `waitFor` kind of a service that waits for one, else null
  waitKindOf =
    unit:
    if hlib.units.kindOf unit == "service" && hlib.units.readinessOf unit == "waitFor" then
      lib.head (lib.attrNames (hlib.units.variantOf unit).readiness.waitFor)
    else
      null;

  # The names in `names` that are enabled units on this machine. Reads only which units exist,
  # so it is safe to call from `requires`.
  present = lib.filter (name: units ? ${name} && units.${name}.enable);
}
