# harmonix's stand-ins for what an init cannot do itself; see providers.services.features.
{
  lib,
  pkgs,
  config,
  hlib,
  ...
}:
let
  cfg = config.providers.services;

  setpriv = lib.getExe' pkgs.util-linux "setpriv";
  busybox = lib.getExe' pkgs.busybox;
  grep = busybox "grep";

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

  # login processes' cgroups before harmonix moved them into a session, by pid
  sessionDir = "/run/harmonix-session-cgroup";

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
  kill = hlib.shell.write "harmonix-cgroup-kill" ''
    cg=${root}/$1
    [ -e "$cg/cgroup.kill" ] || exit 0
    echo 1 > "$cg/cgroup.kill"
    i=0
    while ${grep} -q '^populated 1' "$cg/cgroup.events" 2>/dev/null && [ "$i" -lt 50 ]; do
      ${busybox "sleep"} 0.1
      i=$((i + 1))
    done
    ${busybox "find"} "$cg" -depth -type d -exec ${busybox "rmdir"} {} + 2>/dev/null
    exit 0
  '';

  # For an init with no hook after its unit exits (dinit's stop-command): asks everything in
  # the cgroup at $1 to stop, gives it $2 seconds, then kills what is left.
  #
  # Without the cgroup (no cgroup2), only the main process is asked, by the pid `join` wrote:
  # what dinit's own stop would have done.
  stop = hlib.shell.write "harmonix-cgroup-stop" ''
    cg=${root}/$1
    if ! [ -e ${root}/cgroup.controllers ] || ! [ -e "$cg/cgroup.procs" ]; then
      pid=$(${busybox "cat"} ${pidDir}/$1.pid 2>/dev/null) && kill -TERM "$pid" 2>/dev/null
      exit 0
    fi
    while read -r pid; do
      kill -TERM "$pid" 2>/dev/null
    done < "$cg/cgroup.procs"
    i=0
    while ${grep} -q '^populated 1' "$cg/cgroup.events" 2>/dev/null && [ "$i" -lt "$(($2 * 10))" ]; do
      ${busybox "sleep"} 0.1
      i=$((i + 1))
    done
    exec ${kill} "$1"
  '';

  # A unit's cgroup, relative to /sys/fs/cgroup, or null when it has none here. `user` names
  # the user whose tree the unit is in, null for the system's: a user's units run in their
  # session's cgroup.
  cgroupOf =
    {
      user ? null,
    }:
    name: unit:
    if !cfg.emulate.cgroups || !unit.cgroup.enable || user != null then
      null
    else
      "${unit.cgroup.parent}/${name}";

  # moves this shell into the cgroup at `path`, made with the unit's settings
  #
  # Only where the parent is a cgroup this process may move into: without cgroup2 the unit
  # runs where it is, quietly. Its pid is also written down, for `stop` to fall back on.
  join = path: unit: ''
    ${busybox "mkdir"} -p ${pidDir}/${dirOf path} 2>/dev/null &&
      echo $$ > ${pidDir}/${path}.pid
    if [ -w ${root}/${dirOf path}/cgroup.procs ]; then
      cg=${root}/${path}
      ${busybox "mkdir"} -p "$cg"
      ${writeSettings unit.cgroup.settings}${
        lib.optionalString (unit.cgroup.delegate && unit.user != null) ''
          (cd "$cg" && ${busybox "chown"} ${unit.user} ${delegated})
        ''
      }echo $$ > "$cg/cgroup.procs" || echo "harmonix: cannot enter $cg" >&2
    fi
  '';

  # who makes a login's cgroup: sessiond and elogind make their own, otherwise harmonix does
  sessionManager =
    if config.services.sessiond.enable or false then
      "sessiond"
    else if config.services.elogind.enable or false then
      "elogind"
    else
      null;

  # top-level groups that hold units, not sessions
  unitGroups = lib.filter (group: group != "user") (lib.attrNames cfg.cgroups);

in
{
  inherit
    groupOf
    cgroupOf
    sessionManager
    unitGroups
    ;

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
      "${hlib.shell.write "cgroup-enter-${name}" ''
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
      controllers=$(${busybox "cat"} ${root}/cgroup.controllers)
      for c in $controllers; do
        echo "+$c" > ${root}/cgroup.subtree_control 2>/dev/null
      done
      ${lib.concatStrings (
        lib.mapAttrsToList (group: settings: ''
          cg=${root}/${group}
          ${busybox "mkdir"} -p "$cg"
          for c in $controllers; do
            echo "+$c" > "$cg/cgroup.subtree_control" 2>/dev/null
          done
          ${writeSettings settings}
        '') cfg.cgroups
      )}
    fi
  '';

  # whether logins get harmonix's PAM step (sessionCgroup). systemd's logind places sessions
  # itself, and sessiond's land in `user` already, beside its unit.
  sessionCgroups =
    cfg.supportedFeatures.cgroups
    && cfg.emulate.cgroups
    && cfg.backend != "systemd"
    && sessionManager != "sessiond";

  # A login's cgroup step. Run as root: from PAM (pam_exec, session phase), for the process
  # logging in, or as `<this> <user> <command>...`, for itself, then runs the command.
  #
  # With elogind, which puts each session in a top-level cgroup of its own, it writes the `user`
  # group's settings there. Without a session manager it puts the login in
  # user/session-<pid>, and removes that when the session closes.
  sessionCgroup = hlib.shell.write "harmonix-session-cgroup" (
    ''
      if [ -n "''${PAM_USER:-}" ]; then
        pid=$PPID
      else
        pid=$$
        shift
      fi
    ''
    + (
      if sessionManager == "elogind" then
        ''
          if [ "''${PAM_TYPE:-}" = open_session ]; then
            cg=$(${busybox "sed"} -n 's/^0:://p' /proc/"$pid"/cgroup)
            # with DelegateSessionCgroups= the login is in <session>/leaf
            cg=''${cg%/leaf}
            top=''${cg#/}
            top=''${top%%/*}
            # not placed by elogind: leave it be
            units=" ${lib.concatStringsSep " " unitGroups} "
            case "$units" in
              *" $top "*) top= ;;
            esac
            if [ -n "$top" ]; then
              cg=${root}$cg
              ${writeSettings (cfg.cgroups.user or { })}
            fi
          fi
        ''
      else
        ''
          if [ -w ${root}/user/cgroup.procs ]; then
            cg=${root}/user/session-$pid
            case "''${PAM_TYPE:-open_session}" in
              open_session)
                # where the login process was, to go back to at close
                ${busybox "mkdir"} -p ${sessionDir}
                ${busybox "sed"} -n 's/^0:://p' /proc/"$pid"/cgroup > ${sessionDir}/"$pid"
                ${busybox "mkdir"} -p "$cg"
                echo "$pid" > "$cg/cgroup.procs" || echo "harmonix: cannot enter $cg" >&2
                ;;
              close_session)
                # the login process is still in it, closing the session
                if read -r was < ${sessionDir}/"$pid"; then
                  echo "$pid" > ${root}"$was"/cgroup.procs 2>/dev/null
                fi
                ${busybox "rm"} -f ${sessionDir}/"$pid"
                # the launcher has emptied it; fails, quietly, if something is left
                ${busybox "rmdir"} "$cg" 2>/dev/null
                ;;
            esac
          fi
        ''
    )
    + ''
      [ -n "''${PAM_USER:-}" ] || exec "$@"
    ''
  );
}
