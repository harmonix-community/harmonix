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

  # Shell lines that set $s to this process's session cgroup, relative to /sys/fs/cgroup, or to
  # "" outside one. A session's processes are in <session>/session and its user's units in
  # <session>/delegated/<group>/<unit>.
  #
  # Login units are in the user's manager's cgroup, which is laid out the same. Graphical units are
  # in the session with the display, which the manager names in `session-cgroup`.
  sessionOf = ''
    s=$(${busybox "sed"} -n 's/^0:://p' /proc/self/cgroup)
    case $s in
      */delegated/*) s=''${s%%/delegated/*} ;;
      */session) s=''${s%/session} ;;
      *) s= ;;
    esac
  '';
  graphicalSessionOf = ''
    ${sessionOf}
    at=$(${busybox "cat"} ${hlib.backends.userRoot ''"$(${busybox "id"} -un)"''}/session-cgroup 2>/dev/null)
    s=''${at:-$s}
  '';

  # sets $cg to the cgroup $1 names: a path relative to /sys/fs/cgroup, or `session:<group>/<unit>`
  # for a user's unit. Exits outside a session.
  resolve = ''
    case $1 in
      session:*)
        case $1 in
          session:graphical/*) ${graphicalSessionOf} ;;
          *) ${sessionOf} ;;
        esac
        [ -n "$s" ] || exit 0
        cg=${root}$s/delegated/''${1#session:}
        ;;
      *) cg=${root}/$1 ;;
    esac
  '';

  # Kills everything in the cgroup $1 names (see `resolve`), then removes it and its children.
  # cgroup.kill takes the whole subtree.
  kill = hlib.shell.write "harmonix-cgroup-kill" ''
    ${resolve}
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
  # the cgroup $1 names to stop, gives it $2 seconds, then kills what is left.
  #
  # Without the cgroup (no cgroup2), only the main process is asked, by the pid `join` wrote:
  # what dinit's own stop would have done.
  stop = hlib.shell.write "harmonix-cgroup-stop" ''
    ${resolve}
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

  # A unit's cgroup: relative to /sys/fs/cgroup for a system unit, `session:<group>/<unit>` for a
  # user's (<session>/delegated/<group>/<unit>, found when it starts), or null when it has none
  # here. `user` names the user whose tree the unit is in, null for the system's. The group is
  # `login` or `graphical`, whichever of the user's units it is in.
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
      "session:${if cfg.users.${user}.units.graphical ? ${name} then "graphical" else "login"}/${name}";

  # moves this shell into the cgroup at `path`, made with the unit's settings
  #
  # Only where this process may move into it: without cgroup2, or outside a session's delegated
  # layout, the unit runs where it is, quietly. A system unit's pid is also written down, for
  # `stop` to fall back on.
  join =
    path: unit:
    let
      enter = put: ''
        ${busybox "mkdir"} -p "$cg"
        ${writeSettings unit.cgroup.settings}${
          lib.optionalString (unit.cgroup.delegate && unit.user != null) ''
            (cd "$cg" && ${busybox "chown"} ${unit.user} ${delegated})
          ''
        }${put} || echo "harmonix: cannot enter $cg" >&2
      '';
    in
    if lib.hasPrefix "session:" path then
      ''
        ${if lib.hasPrefix "session:graphical/" path then graphicalSessionOf else sessionOf}
        # moving from <session>/session takes write access to <session>'s cgroup.procs
        if [ -n "$s" ] && [ -w ${root}"$s"/cgroup.procs ]; then
          cg=${root}$s/delegated/${lib.removePrefix "session:" path}
          # the group's own cgroup, which passes the session's controllers on to its units
          ${busybox "mkdir"} -p "''${cg%/*}"
          for c in $(${busybox "cat"} "''${cg%/*}/cgroup.controllers"); do
            echo "+$c" > "''${cg%/*}/cgroup.subtree_control" 2>/dev/null
          done
          # from the manager's cgroup to a session's it takes root; see broker.rs
          ${enter ''{ echo $$ > "$cg/cgroup.procs"; } 2>/dev/null || ${cfg.user.sessionLauncher} --enter $$ "''${cg#${root}}"''}
        fi
      ''
    else
      ''
        ${busybox "mkdir"} -p ${pidDir}/${dirOf path} 2>/dev/null &&
          echo $$ > ${pidDir}/${path}.pid
        if [ -w ${root}/${dirOf path}/cgroup.procs ]; then
          cg=${root}/${path}
          ${enter ''echo $$ > "$cg/cgroup.procs"''}
        fi
      '';

  # splits the session cgroup $S for $user and moves $pid into S/session
  split = ''
    ${busybox "mkdir"} -p "$S/session" "$S/delegated"
    echo "$pid" > "$S/session/cgroup.procs" || echo "harmonix: cannot enter $S/session" >&2
    # S holds no process now, so it may enable controllers for its children
    for c in $(${busybox "cat"} "$S/cgroup.controllers"); do
      echo "+$c" > "$S/cgroup.subtree_control" 2>/dev/null
      echo "+$c" > "$S/delegated/cgroup.subtree_control" 2>/dev/null
    done
    for d in "$S" "$S/session" "$S/delegated"; do
      (cd "$d" && ${busybox "chown"} "$user" ${delegated})
    done
  '';

  # what the session manager does with a session's cgroup (providers.session)
  sessionCgroupBy =
    config.providers.session.implementations.${config.providers.session.backend}.cgroup;

  # top-level groups that hold units, not sessions
  unitGroups = lib.filter (group: group != "user") (lib.attrNames cfg.cgroups);

in
{
  inherit
    groupOf
    cgroupOf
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
  # itself.
  sessionCgroups = cfg.supportedFeatures.cgroups && cfg.emulate.cgroups && cfg.backend != "systemd";

  # Shell lines, as root, that move this shell into the cgroup of $user's service manager, laid out
  # as a session's, and out again, killing what is left there and removing it.
  managerCgroup =
    let
      whenever = lib.optionalString hlib.emulation.sessionCgroups;
    in
    {
      enter = whenever ''
        if [ -e ${root}/cgroup.controllers ]; then
          S=${root}/user/manager-$user
          pid=$$
          ${split}
        fi
      '';
      leave = whenever ''
        if [ -e ${root}/cgroup.controllers ]; then
          echo $$ > ${root}/cgroup.procs
          ${kill} "user/manager-$user"
        fi
      '';
    };

  # A login's cgroup step. Run as root: from PAM (pam_exec, session phase, after the session
  # manager's line), for the process logging in, or as `<this> <user> <command>...`, for itself,
  # then runs the command.
  #
  # Every session cgroup S ends up as S/session, holding the login, and S/delegated, the user's,
  # where their units make their cgroups. elogind does that itself (DelegateSessionCgroups=);
  # this writes the `user` group's settings in S. For sessiond's sessions it does the split. With
  # no session manager it makes S as user/session-<pid>, does the split, and removes it all when
  # the session closes.
  sessionCgroup =
    let
      # the login process's cgroup, relative to /sys/fs/cgroup
      own = ''cg=$(${busybox "sed"} -n 's/^0:://p' /proc/"$pid"/cgroup)'';

      # clears $cg when it is a unit group's, which no session manager placed
      guard = ''
        top=''${cg#/}
        top=''${top%%/*}
        units=" ${lib.concatStringsSep " " unitGroups} "
        case "$units" in
          *" $top "*) cg= ;;
        esac
        [ "$cg" = / ] && cg=
      '';
    in
    hlib.shell.write "harmonix-session-cgroup" (
      ''
        if [ -n "''${PAM_USER:-}" ]; then
          ${lib.optionalString (sessionCgroupBy != "laid-out") "user=$PAM_USER"}
          pid=$PPID
        else
          ${lib.optionalString (sessionCgroupBy != "laid-out") "user=$1"}
          pid=$$
          shift
        fi
        [ -e ${root}/cgroup.controllers ] || { [ -n "''${PAM_USER:-}" ] || exec "$@"; exit 0; }
      ''
      + (
        if sessionCgroupBy == "laid-out" then
          ''
            if [ "''${PAM_TYPE:-}" = open_session ]; then
              ${own}
              cg=''${cg%/session}
              ${guard}
              if [ -n "$cg" ]; then
                cg=${root}$cg
                ${writeSettings (cfg.cgroups.user or { })}
              fi
            fi
          ''
        else if sessionCgroupBy == "made" then
          ''
            if [ "''${PAM_TYPE:-}" = open_session ]; then
              ${own}
              ${guard}
              if [ -n "$cg" ]; then
                S=${root}$cg
                ${split}
              fi
            fi
          ''
        else
          ''
            S=${root}/user/session-$pid
            case "''${PAM_TYPE:-open_session}" in
              open_session)
                # where the login process was, to go back to at close
                ${busybox "mkdir"} -p ${sessionDir}
                ${busybox "sed"} -n 's/^0:://p' /proc/"$pid"/cgroup > ${sessionDir}/"$pid"
                ${split}
                ;;
              close_session)
                # this script too, forked by the login process: out first, or what it forks
                # below would keep the session populated
                echo $$ > ${root}/cgroup.procs
                # the login process is still in it, closing the session: back where it was, or
                # to the root, which takes any process
                was=
                read -r was < ${sessionDir}/"$pid"
                echo "$pid" > ${root}"$was"/cgroup.procs 2>/dev/null ||
                  echo "$pid" > ${root}/cgroup.procs
                ${busybox "rm"} -f ${sessionDir}/"$pid"
                # removed once empty, in the background: what the session leaves may take a
                # moment to exit. What is still there after 10s stays.
                (
                  i=0
                  while ${grep} -q '^populated 1' "$S/cgroup.events" 2>/dev/null && [ "$i" -lt 100 ]; do
                    ${busybox "sleep"} 0.1
                    i=$((i + 1))
                  done
                  ${busybox "find"} "$S" -depth -type d -exec ${busybox "rmdir"} {} + 2>/dev/null
                ) </dev/null >/dev/null 2>&1 &
                ;;
            esac
          ''
      )
      + ''
        [ -n "''${PAM_USER:-}" ] || exec "$@"
      ''
    );
}
