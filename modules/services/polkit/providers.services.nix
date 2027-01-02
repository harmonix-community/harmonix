# services.polkit as providers.services units
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.polkit;
in
{
  # the agent, among every user's graphical units, as a submodule extension: listing the users
  # would recurse
  options.providers.services.users = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule {
        config.units.graphical.polkit-agent = lib.mkIf (cfg.enable && cfg.agent.enable) {
          description = "polkit authentication agent";
          type.service.command = cfg.agent.command;
        };
      }
    );
  };

  config = lib.mkIf cfg.enable {
    providers.services.units.polkit = {
      description = "policykit authorization manager";

      # the bus, the logger, and the session trackers polkit asks about active sessions
      requires = [
        "tmpfiles-setup"
      ]
      ++ hlib.units.present [
        "dbus"
        "syslogd"
        "elogind"
        "sessiond"
      ];

      type.service.command =
        "${cfg.package.out}/lib/polkit-1/polkitd --no-debug --replace "
        + lib.optionalString cfg.debug "--log-level=debug";
    };
  };
}
