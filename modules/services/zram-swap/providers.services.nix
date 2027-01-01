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

      # after modprobe has loaded zram (boot.kernelModules), which makes zram0
      requires = hlib.units.present [ "modprobe" ];

      path = [
        # util-linux first, for its mkswap and swapon
        pkgs.util-linuxMinimal
        pkgs.busybox
      ];

      # Through sysfs, not zramctl: nixpkgs' zramctl waits for udevd to record the device, and
      # without udevd it fails.
      type.oneshot.command = hlib.shell.write "zram-swap" ''
        set -eu
        grep -q zram /proc/swaps && exit 0

        # zram0 if unused, else a new device
        size=
        [ -e /sys/block/zram0/disksize ] && read -r size </sys/block/zram0/disksize
        if [ "$size" = 0 ]; then
          n=0
        else
          read -r n </sys/class/zram-control/hot_add
        fi
        sys=/sys/block/zram$n
        dev=/dev/zram$n

        mem_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
        # the algorithm first: the kernel refuses it once the device has a size
        echo ${lib.escapeShellArg cfg.algorithm} >"$sys/comp_algorithm"
        echo "$((mem_kb * ${toString cfg.memoryPercent} / 100))K" >"$sys/disksize"

        # the device manager makes the node
        tries=0
        while [ ! -b "$dev" ]; do
          tries=$((tries + 1))
          if [ "$tries" -gt 50 ]; then
            echo "zram-swap: $dev did not appear" >&2
            exit 1
          fi
          sleep 0.1
        done

        mkswap "$dev" >/dev/null
        swapon -p ${toString cfg.priority} "$dev"
      '';
    };
  };
}
