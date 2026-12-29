# providers.devices: device manager stages and libudev.
{
  lib,
  pkgs,
  config,
  ...
}:
let
  cfg = config.providers.devices;

  # in boot order; a stage with a null command has no unit
  stages = [
    {
      stage = "daemon";
      unit = cfg.daemon;
      present = cfg.daemon != null;
    }
    {
      stage = "coldplugged";
      unit = "devices-coldplugged";
      present = cfg.coldplug != null;
    }
    {
      stage = "settled";
      unit = "devices-settled";
      present = cfg.settle != null;
    }
  ];

  # Latest present stage up to `stage`. A null stage can be covered by an earlier one:
  # mdevd's coldplug waits for the queue, so on mdevd "settled" is the coldplug.
  upTo =
    stage:
    let
      index =
        lib.lists.findFirstIndex (s: s.stage == stage)
          (throw "providers.devices.lib.upTo: no stage `${stage}`; one of daemon, coldplugged, settled")
          stages;
      had = lib.filter (s: s.present) (lib.take (index + 1) stages);
    in
    map (s: s.unit) (lib.take 1 (lib.reverseList had));

  # libraries that link a libudev, rebuilt against cfg.libudev wherever a package takes one
  libudevUsers = [
    "libgudev"
    "libusb1"
    "libcamera"
    "libinput"
    "libwacom"
    "libmtp"
  ];

  # Tests are skipped: they run under umockdev, which mocks systemd's libudev.
  withLibudev =
    pkg:
    if cfg.libudev == null || !(pkg ? override) then
      pkg
    else
      (pkg.override (
        lib.intersectAttrs (lib.functionArgs pkg.override) (
          {
            udev = cfg.libudev;
            eudev = cfg.libudev;
          }
          // lib.genAttrs libudevUsers (name: withLibudev pkgs.${name})
        )
      )).overrideAttrs
        { doCheck = false; };
in
{
  inherit upTo withLibudev;
}
