# services.powertop as providers.services units.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.powertop;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.powertop = {
      description = "powertop tunings";

      # tunes the devices present, so it waits for the device manager to settle
      requires = hlib.units.present [ "syslogd" ] ++ hlib.devices.upTo "settled";

      type.oneshot.command = "${lib.getExe cfg.package} --auto-tune";

      # powertop loads msr
      path = [ pkgs.kmod ];
    };
  };
}
