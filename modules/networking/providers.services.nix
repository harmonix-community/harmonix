# The hostname, and the wait for a route, as providers.services units.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
{
  config = {
    providers.services.units.set-hostname = {
      description = "apply the configured hostname";
      type.oneshot.command = "${lib.getExe' pkgs.nettools "hostname"} -F /etc/hostname";

      # no requires; units that use the hostname (the logger, mDNS) require this
    };

    providers.services.units.network-online = {
      description = "wait for a default route";

      # after whatever makes a route on this machine. Only units that require this one wait
      # for the network.
      requires = hlib.units.present [
        "ifupdown-ng"
        "dhcpcd"
        "network-manager"
        "iwd"
      ];

      # Unbounded, like finit's `net/route/default`. Polls every 0.1s for 5s, then every second.
      type.oneshot.command = hlib.shell.write "network-online" ''
        polls=0
        while :; do
          # no `[ -s ]`: procfs files always report size 0
          if ${lib.getExe' pkgs.busybox "grep"} -qsE '^[^	]+	00000000	' /proc/net/route; then
            exit 0
          fi

          if [ "$polls" -lt 50 ]; then
            polls=$((polls + 1))
            ${lib.getExe' pkgs.busybox "sleep"} 0.1
          else
            ${lib.getExe' pkgs.busybox "sleep"} 1
          fi
        done
      '';
    };
  };
}
