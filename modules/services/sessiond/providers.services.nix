# services.sessiond as providers.services units.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.sessiond;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.sessiond = {
      description = "Session management daemon";

      # the bus it is reached over, the logger, and /run
      requires = [
        "tmpfiles-setup"
      ]
      ++ hlib.units.present [
        "dbus"
        "syslogd"
      ];

      type.service = {
        # a restart ends every session; a change applies on the next boot
        restartIfChanged = false;

        # sessiond makes users' cgroups beside its own, in its cgroup's parent. Most backends
        # leave services in the root cgroup, whose "parent" is /sys/fs: every session then
        # fails, and pam_sessiond is optional, so logins go on with no XDG_RUNTIME_DIR. Where
        # the backend has not placed it (finit and openrc do), give it a cgroup of its own.
        command = "${hlib.shell.write "sessiond" ''
          if [ "$(${lib.getExe' pkgs.busybox "cat"} /proc/self/cgroup)" = "0::/" ]; then
            ${lib.getExe' pkgs.busybox "mkdir"} -p /sys/fs/cgroup/sessiond
            echo $$ > /sys/fs/cgroup/sessiond/cgroup.procs
          fi
          exec ${lib.getExe' cfg.package "sessiond"} --config ${cfg.configFile} --log-target syslog
        ''}";

        # sd_notify where the backend supports it, otherwise ready once spawned
        readiness =
          if lib.elem "notify" config.providers.services.supportedFeatures.readiness then
            "notify"
          else
            "fork";
      };

      environment =
        if cfg.debug then
          {
            LOG_LEVEL = "debug";
          }
        else
          {
            LOG_LEVEL = lib.mkDefault "info";
          };
    };
  };
}
