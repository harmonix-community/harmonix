# A user's service manager, from their first login to some seconds after their last logout.
#
# PAM runs `hook` for every login that opens a session: at a terminal, over SSH or from a display
# manager. It notes the session and makes sure the user's manager is up before the login goes on.
# The manager (pkgs/harmonix/crates/session-launch, manager.rs) owns the user's session bus and
# supervisor, and ends itself once no session is left.
#
# It belongs to no session, so it has a cgroup of its own: user/manager-<name>, laid out as a
# session's, and removed with everything in it when the manager ends.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.providers.services;

  session = config.providers.session.implementations.${config.providers.session.backend};

  busybox = lib.getExe' pkgs.busybox;
  launcher = cfg.user.sessionLauncher;
  systemd = cfg.backend == "systemd";

  # the users who have something to start
  users = lib.filter (user: cfg.user.implementationOf user != null) (lib.attrNames cfg.users);

  # the STATE of manager.rs: for each user, `sessions`, a file per session named after the process
  # that opened it, `env`, the last login's environment, and `broker`
  state = "/run/harmonix-user-sessions";

  # Runs a user's manager and what it needs root for, until it ends. As root, outside any session.
  runManager = hlib.shell.write "harmonix-user-manager" ''
    user=$1
    dir=${state}/$user

    # one at a time, to the end of the cleanup below. Not for what this starts: closed in each.
    exec 9> "$dir/lock"
    ${busybox "flock"} -n 9 || exit 0

    . "$dir/env"
    IFS=: read -r _ _ uid gid _ HOME SHELL <<EOF
    $(${busybox "grep"} "^$user:" /etc/passwd)
    EOF
    export HOME SHELL USER="$user" LOGNAME="$user"

    ${hlib.emulation.managerCgroup.enter}
    ${lib.optionalString (session.holdRuntimeDir != null) ''${session.holdRuntimeDir} "$uid" 1 9>&-''}

    broker=
    ${lib.optionalString hlib.emulation.sessionCgroups ''
      ${launcher} --broker "$user" "$uid" 9>&- &
      broker=$!
    ''}
    ${lib.getExe' pkgs.util-linux "setpriv"} --reuid "$uid" --regid "$gid" --init-groups -- \
      ${launcher} --manager "$user" --linger ${toString cfg.user.stopDelay} --log manager 9>&- &
    manager=$!

    trap 'kill -TERM $manager' TERM INT HUP
    while kill -0 $manager 2>/dev/null; do
      wait $manager
    done

    [ -z "$broker" ] || kill -KILL $broker
    ${busybox "rm"} -f "$dir/broker"
    ${hlib.emulation.managerCgroup.leave}
    ${lib.optionalString (session.holdRuntimeDir != null) ''${session.holdRuntimeDir} "$uid" -1 9>&-''}
    exit 0
  '';

  start =
    if systemd then
      # a process of a login's would be stopped with the unit the login is in
      ''${lib.getExe' config.init.systemd.package "systemctl"} start --no-block "user-session@$user.service"''
    else
      ''${busybox "env"} -i ${busybox "setsid"} ${runManager} "$user" </dev/null >"$out" 2>&1 &'';

  # The manager's start and the session's count, from PAM: pam_exec, as root, its parent the
  # process that opens and closes the session.
  hook = hlib.shell.write "harmonix-user-session" ''
    umask 022
    user=$PAM_USER
    case $user in
      ${lib.concatMapStringsSep " | " lib.escapeShellArg users}) ;;
      *) exit 0 ;;
    esac
    dir=${state}/$user

    case $PAM_TYPE in
      open_session)
        ${busybox "mkdir"} -p "$dir/sessions"
        : > "$dir/sessions/$PPID"
        # made at boot too, which an early login does not wait for
        ${hlib.backends.userRootSetup} "$user"

        # What the user's units get, as the login services set it up, without what is only true of
        # this session.
        (
          unset DISPLAY WAYLAND_DISPLAY XAUTHORITY DBUS_SESSION_BUS_ADDRESS \
            XDG_CURRENT_DESKTOP XDG_SEAT XDG_VTNR \
            SSH_CONNECTION SSH_CLIENT SSH_TTY SSH_AUTH_INFO_0 \
            XDG_SESSION_ID XDG_SESSION_TYPE XDG_SESSION_CLASS XDG_SESSION_DESKTOP \
            PAM_USER PAM_RUSER PAM_RHOST PAM_SERVICE PAM_TTY PAM_TYPE
          umask 077
          export -p > "$dir/env.$PPID"
          ${busybox "mv"} -f "$dir/env.$PPID" "$dir/env"
        )

        # where a unit without a logger writes, as the system's do
        out=/dev/console
        { : > "$out"; } 2>/dev/null || out=/dev/null

        # the login waits for the manager, but not for ever: one that is stopping has to finish
        # before the next starts
        deadline=$(($(${busybox "date"} +%s) + 15))
        until ${launcher} --attach "$user"; do
          if [ "$(${busybox "date"} +%s)" -ge "$deadline" ]; then
            echo "harmonix: the service manager for $user did not come up" > "$out"
            break
          fi
          ${start}
          ${busybox "sleep"} 0.2
        done
        ;;
      close_session)
        ${busybox "rm"} -f "$dir/sessions/$PPID"
        # the manager then sees the session is gone
        ${launcher} --wake "$user"
        ;;
    esac
    exit 0
  '';

  # a login's own programs find the bus by this
  busEnvironment = pkgs.writeText "harmonix-session-bus.conf" ''
    DBUS_SESSION_BUS_ADDRESS OVERRIDE=unix:path=''${XDG_RUNTIME_DIR}/bus
  '';
in
{
  options.providers.services.user = {
    stopDelay = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 5;
      example = 0;
      description = ''
        How many seconds a user's service manager, their session bus and their `units.login` keep
        running after their last session ends. It spares them a restart between logins that follow
        each other closely, such as several `scp` in a row.

        Under sessiond there is no delay: it removes the user's runtime directory with their last
        session, and everything stops then.
      '';
    };

    runManager = lib.mkOption {
      type = lib.types.package;
      internal = true;
      readOnly = true;
      default = runManager;
      description = "Given a username, runs their service manager until it ends. As root.";
    };

    pam = lib.mkOption {
      type = lib.types.lines;
      internal = true;
      readOnly = true;
      default = lib.optionalString (users != [ ]) (
        lib.optionalString config.services.dbus.enable ''
          session [success=ignore default=1] pam_succeed_if.so quiet user in ${lib.concatStringsSep ":" users}
          session optional pam_env.so conffile=${busEnvironment} readenv=0
        ''
        + "session optional pam_exec.so quiet ${hook}"
      );
      description = "The PAM session lines that start and count for users' service managers.";
    };
  };
}
