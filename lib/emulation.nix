# harmonix's stand-ins for what an init cannot do itself; see providers.services.features.
{
  lib,
  pkgs,
  config,
  ...
}:
let
  cfg = config.providers.services;

  setpriv = lib.getExe' pkgs.util-linux "setpriv";
  coreutils = lib.getExe' pkgs.coreutils;
  grep = lib.getExe pkgs.gnugrep;

  # a unit's group, or its user's primary group, or null if neither is known here
  groupOf =
    unit:
    if unit.group != null then
      unit.group
    else if unit.user != null then
      config.users.users.${unit.user}.group or null
    else
      null;

  root = "/sys/fs/cgroup";

  # system units' pids, by cgroup path, for `stop` where there is no cgroup
  pidDir = "/run/harmonix-cgroup";

  # what a user must own of a cgroup to manage its subtree (cgroup v2 delegation)
  delegated = ". cgroup.procs cgroup.subtree_control cgroup.threads";

  # `settings`, written into the cgroup at $cg. A file the kernel refuses is reported, not fatal.
  writeSettings =
    settings:
    lib.concatStrings (
      lib.mapAttrsToList (file: value: ''
        printf '%s\n' ${lib.escapeShellArg (toString value)} > "$cg"/${lib.escapeShellArg file} ||
          echo "harmonix: cannot set ${file} in $cg" >&2
      '') settings
    );

  # Kills everything in the cgroup at $1, relative to /sys/fs/cgroup, then removes it and its
  # children. cgroup.kill takes the whole subtree.
  kill = pkgs.writeScript "harmonix-cgroup-kill" ''
    #!${pkgs.runtimeShell}
    cg=${root}/$1
    [ -e "$cg/cgroup.kill" ] || exit 0
    echo 1 > "$cg/cgroup.kill"
    i=0
    while ${grep} -q '^populated 1' "$cg/cgroup.events" 2>/dev/null && [ "$i" -lt 50 ]; do
      ${coreutils "sleep"} 0.1
      i=$((i + 1))
    done
    ${lib.getExe' pkgs.findutils "find"} "$cg" -depth -type d -exec ${coreutils "rmdir"} {} + 2>/dev/null
    exit 0
  '';

  # For an init with no hook after its unit exits (dinit's stop-command): asks everything in
  # the cgroup at $1 to stop, gives it $2 seconds, then kills what is left.
  #
  # Without the cgroup (no cgroup2), only the main process is asked, by the pid `join` wrote:
  # what dinit's own stop would have done.
  stop = pkgs.writeScript "harmonix-cgroup-stop" ''
    #!${pkgs.runtimeShell}
    cg=${root}/$1
    if ! [ -e ${root}/cgroup.controllers ] || ! [ -e "$cg/cgroup.procs" ]; then
      pid=$(${coreutils "cat"} ${pidDir}/$1.pid 2>/dev/null) && kill -TERM "$pid" 2>/dev/null
      exit 0
    fi
    while read -r pid; do
      kill -TERM "$pid" 2>/dev/null
    done < "$cg/cgroup.procs"
    i=0
    while ${grep} -q '^populated 1' "$cg/cgroup.events" 2>/dev/null && [ "$i" -lt "$(($2 * 10))" ]; do
      ${coreutils "sleep"} 0.1
      i=$((i + 1))
    done
    exec ${kill} "$1"
  '';

  # A unit's cgroup, relative to /sys/fs/cgroup, or null when it has none here. `user` names
  # the user whose tree the unit is in, null for the system's.
  cgroupOf =
    {
      user ? null,
    }:
    name: unit:
    if !cfg.emulate.cgroups || !unit.cgroup.enable then
      null
    else if user == null then
      "${unit.cgroup.parent}/${name}"
    else
      "user/${user}/${name}";

  # moves this shell into the cgroup at `path`, made with the unit's settings
  #
  # Only where the parent is a cgroup this process may move into: without cgroup2, or in a
  # session that did not go through PAM, the unit runs where it is, quietly. A system unit's
  # pid is also written down, for `stop` to fall back on.
  join = path: unit: ''
    ${
      lib.optionalString (!lib.hasPrefix "user/" path) ''
        ${coreutils "mkdir"} -p ${pidDir}/${dirOf path} 2>/dev/null &&
          echo $$ > ${pidDir}/${path}.pid
      ''
    }if [ -w ${root}/${dirOf path}/cgroup.procs ]; then
      cg=${root}/${path}
      ${coreutils "mkdir"} -p "$cg"
      ${writeSettings unit.cgroup.settings}${
        lib.optionalString (unit.cgroup.delegate && unit.user != null) ''
          (cd "$cg" && ${coreutils "chown"} ${unit.user} ${delegated})
        ''
      }echo $$ > "$cg/cgroup.procs" || echo "harmonix: cannot enter $cg" >&2
    fi
  '';
in
{
  inherit groupOf cgroupOf;

  # The prefix that runs a unit's command as its user and group. Plain words, so it fits a
  # shell line and dinit's `command =` alike. "" for a unit with no user, and null for one
  # whose group cannot be resolved here: the backend then switches the user its own way.
  group =
    unit:
    if unit.user == null then
      ""
    else if groupOf unit == null then
      null
    else
      "${setpriv} --reuid ${unit.user} --regid ${groupOf unit} --init-groups -- ";

  # Shell lines that move the running shell into a unit's cgroup, for a backend with a hook
  # before the unit starts that its process inherits from (openrc's start_pre). "" without one.
  cgroupJoin =
    scope: name: unit:
    let
      path = cgroupOf scope name unit;
    in
    lib.optionalString (path != null) (join path unit);

  # The prefix that moves a unit into its cgroup before its command runs: plain words, like
  # `group`, and "" for a unit without one. It only places the unit: the backend kills the
  # cgroup once the unit has stopped, with `cgroupKill`.
  cgroupEnter =
    scope: name: unit:
    let
      path = cgroupOf scope name unit;
    in
    if path == null then
      ""
    else
      "${pkgs.writeScript "cgroup-enter-${name}" ''
        #!${pkgs.runtimeShell}
        ${join path unit}
        exec "$@"
      ''} ";

  # The command that kills what is left in a unit's cgroup once it has stopped, or null.
  cgroupKill =
    scope: name: unit:
    let
      path = cgroupOf scope name unit;
    in
    if path == null then null else "${kill} ${path}";

  # dinit's stop-command for a unit: TERM everything in its cgroup, then kill. Null without one.
  cgroupStop =
    scope: name: unit:
    let
      path = cgroupOf scope name unit;
      grace = unit.type.service.stopTimeout or null;
    in
    if path == null then null else "${stop} ${path} ${toString (if grace == null then 10 else grace)}";

  # Makes the top-level groups, with every controller enabled below them. For activation.
  cgroupSetup = ''
    if [ -w ${root}/cgroup.subtree_control ]; then
      controllers=$(${coreutils "cat"} ${root}/cgroup.controllers)
      for c in $controllers; do
        echo "+$c" > ${root}/cgroup.subtree_control 2>/dev/null
      done
      ${lib.concatStrings (
        lib.mapAttrsToList (group: settings: ''
          cg=${root}/${group}
          ${coreutils "mkdir"} -p "$cg"
          for c in $controllers; do
            echo "+$c" > "$cg/cgroup.subtree_control" 2>/dev/null
          done
          ${writeSettings settings}
        '') cfg.cgroups
      )}
    fi
  '';

  # whether logins need harmonix's user/<name> cgroup (sessionCgroup): wherever users' units are
  # placed by harmonix. finit places system units itself but gives users nothing; systemd's
  # users run its own user manager, whose cgroup logind delegates.
  userCgroups = cfg.supportedFeatures.cgroups && cfg.emulate.cgroups && cfg.backend != "systemd";

  # Puts a session in user/<name>/session-<pid> and hands user/<name> to the user, so their
  # supervisor can make its units' cgroups there. Run as root: from PAM (pam_exec, session
  # phase), which moves the process logging in, or as `<this> <user> <command>...`, which moves
  # itself and runs the command.
  sessionCgroup = pkgs.writeScript "harmonix-session-cgroup" ''
    #!${pkgs.runtimeShell}
    if [ -n "$PAM_USER" ]; then
      [ "$PAM_TYPE" = open_session ] || exit 0
      user=$PAM_USER
      pid=$PPID
    else
      user=$1
      pid=$$
      shift
    fi
    if [ -w ${root}/user/cgroup.procs ]; then
      cg=${root}/user/$user
      ${coreutils "mkdir"} -p "$cg/session-$pid"
      (cd "$cg" && ${coreutils "chown"} "$user" ${delegated})
      for c in $(${coreutils "cat"} ${root}/user/cgroup.subtree_control); do
        echo "+$c" > "$cg/cgroup.subtree_control" 2>/dev/null
      done
      ${coreutils "chown"} "$user" "$cg/session-$pid" "$cg/session-$pid/cgroup.procs"
      echo "$pid" > "$cg/session-$pid/cgroup.procs" ||
        echo "harmonix: cannot enter $cg/session-$pid" >&2
    fi
    [ -n "$PAM_USER" ] || exec "$@"
  '';
}
