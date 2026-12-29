# services.keyd as providers.services units
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.keyd;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.keyd = {
      description = "keyd, a key remapping daemon";

      # after settle: keyd grabs the keyboards present when it starts
      requires = [
        "tmpfiles-setup"
      ]
      ++ hlib.units.present [ "syslogd" ]
      ++ hlib.devices.upTo "settled";

      # every source file of /etc/keyd; a change reloads keyd (see `reload`)
      type.service.reloadTriggers = lib.mapAttrsToList (_: v: v.source) cfg.configTree;

      type.service = {
        command = "${cfg.package}/bin/keyd";

        # re-reads the configuration without dropping the keyboard grabs
        reload = "${cfg.package}/bin/keyd reload";
      };

      environment = lib.optionalAttrs cfg.debug { KEYD_DEBUG = "2"; };
    };
  };
}
