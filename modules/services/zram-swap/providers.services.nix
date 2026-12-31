# services.zram-swap as providers.services units.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.zram-swap;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.zram-swap = {
      description = "zram swap (${toString cfg.memoryPercent}% RAM, ${cfg.algorithm})";

      # after zram is loaded (boot.kernelModules): zramctl --find gives up before a module it
      # loads itself has made a device
      requires = hlib.units.present [ "modprobe" ];

      path = [
        # util-linux first, for zramctl and its own mkswap and swapon
        pkgs.util-linux
        pkgs.busybox
      ];

      type.oneshot.command = hlib.shell.write "zram-swap" ''
        set -eu
        grep -q zram /proc/swaps && exit 0
        mem_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
        dev=$(zramctl --find --size "$((mem_kb * ${toString cfg.memoryPercent} / 100))K" --algorithm ${cfg.algorithm})
        mkswap "$dev" >/dev/null
        swapon -p ${toString cfg.priority} "$dev"
      '';
    };
  };
}
