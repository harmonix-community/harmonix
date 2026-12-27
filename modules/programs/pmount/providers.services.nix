# What pmount puts in place, as providers.services rules and units.
{ hlib }:
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.pmount;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.tmpfiles.rules = [
      {
        type = "directory";
        path = "/media";
      }
    ];
  };
}
