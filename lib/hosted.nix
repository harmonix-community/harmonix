# rc.init and rc.shutdown for a minimal PID 1 that runs the service manager as its child.
#
# rc.shutdown receives `reboot` or `poweroff` as $1. It stops the service manager, ends every
# process left, then syncs and reboots. The init does not wait for it, so it is the whole way
# down.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  message = ''
    providers.services.backend "${config.providers.services.backend}" cannot run under
    providers.init.backend "${config.providers.init.backend}": it does not offer
    providers.services.pid1.hosted. Use providers.init.backend = "self".
  '';

  # the scripts need it before assertions are checked, so fail here with the same message
  hosted =
    if config.providers.services.pid1.hosted != null then
      config.providers.services.pid1.hosted
    else
      throw message;

  harmonixPower = lib.getExe hlib.packages.harmonix.harmonix-power;

  # Everything left, e.g. what login sessions started: TERM all but PID 1 and this script,
  # wait until no user processes remain (kernel threads and zombies have an empty cmdline),
  # then KILL the rest. Builtins only, so the scan starts no processes. Then reboot or power off.
  rcfinal = hlib.shell.write "rc.final" ''
    kill -s TERM -1 2>/dev/null
    kill -s CONT -1 2>/dev/null
    i=0
    while [ "$i" -lt 50 ]; do
      left=
      for p in /proc/[0-9]*; do
        pid=''${p#/proc/}
        [ "$pid" = 1 ] || [ "$pid" = $$ ] && continue
        # empty for kernel threads and zombies
        c=
        IFS= read -r c < "$p/cmdline" 2>/dev/null
        [ -n "$c" ] && { left=1; break; }
      done
      [ -n "$left" ] || break
      ${lib.getExe' pkgs.busybox "sleep"} 0.1
      i=$((i + 1))
    done
    kill -s KILL -1 2>/dev/null

    exec ${harmonixPower} "$1"
  '';
in
{
  # the service manager's `child` and `stop`, for inits that run them their own way
  inherit hosted;

  # compiled, not a script: no shell between PID 1 and the service manager
  rcinit = hlib.shell.wrap "rc.init" (lib.filter (w: w != "") (lib.splitString " " hosted.child));

  # exec keeps this script's pid, which rc.final skips
  rcshutdown = hlib.shell.write "rc.shutdown" ''
    ${hosted.stop}
    exec ${rcfinal} "$1"
  '';

  # rc.shutdown without the stop, for inits that stop the service manager themselves
  inherit rcfinal;

  # `rcinit` splits the child's command line on spaces, for inits that exec rc.init without a shell
  childAssertion = {
    assertion =
      let
        child = config.providers.services.pid1.hosted.child or "";
      in
      !(lib.any (c: lib.hasInfix c child) [
        "'"
        "\""
        "\\"
      ]);
    message = "providers.services.pid1.hosted.child must not quote or escape: rc.init splits it on spaces.";
  };

  # every hosting init asserts this
  assertion = {
    assertion = config.providers.services.pid1.hosted != null;
    inherit message;
  };
}
