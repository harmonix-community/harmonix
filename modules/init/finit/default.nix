# finit's options. The backend is in ./providers.services.nix, its initrd in ./initrd.nix.
{ config, lib, ... }:
let
  removed =
    path: replacement:
    lib.mkRemovedOptionModule path "finit is configured through providers.services; use ${replacement}.";

  stanzas = "providers.services.units";
in
{
  imports = [
    ./initrd.nix
    ./providers.services.nix
    (lib.mkRenamedOptionModule [ "finit" "enable" ] [ "init" "finit" "enable" ])

    (lib.mkRemovedOptionModule [ "finit" "package" ] ''
      Override pkgs.finit with an overlay instead.
    '')
    (removed [ "finit" "services" ] stanzas)
    (removed [ "finit" "tasks" ] stanzas)
    (removed [ "finit" "run" ] stanzas)
    (removed [ "finit" "sysv" ] stanzas)
    (removed [ "finit" "ttys" ] "services.getty")
    (removed [ "finit" "environment" ] "${stanzas}.<name>.environment")
    (removed [ "finit" "path" ] "${stanzas}.<name>.path")
    (removed [ "finit" "tmpfiles" "rules" ] "providers.services.tmpfiles.rules")
    (removed [ "finit" "tmpfiles" "clean" ] "providers.scheduler.tasks")
    (removed [ "finit" "readiness" ] "${stanzas}.<name>.type.service.readiness")
    (removed [ "finit" "runlevel" ] stanzas)
    (removed [ "finit" "cgroups" ] stanzas)
    (removed [ "finit" "rlimits" ] stanzas)
    (removed [ "finit" "settings" ] stanzas)
    (removed [ "boot" "initrd" "finit" ] "providers.services.initrd.units")
  ];

  options.init.finit.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    example = true;
    description = ''
      Whether to boot finit as PID 1. Sets {option}`providers.services.backend` to `finit` by
      default.
    '';
  };

  config = lib.mkIf config.init.finit.enable {
    providers.services.backend = lib.mkDefault "finit";
  };
}
