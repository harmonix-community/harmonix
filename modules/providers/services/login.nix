# A user's login, and their service manager from their first login to some seconds after their last
# logout. `harmonix-session` (pkgs/harmonix/crates/session) does all of it.
#
# PAM runs it for every login that opens a session: at a terminal, over SSH or from a display
# manager. At the start it lays out the session's cgroup, notes the session, sets the user's
# variables and makes sure their manager is up before the login goes on. At the end it clears up
# and tells the manager, which ends itself once no session is left.
#
# The manager belongs to no session, so it has a cgroup of its own: user/manager-<name>, laid out
# as a session's, and removed with everything in it when the manager ends.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.providers.services;

  inherit (config.providers.session) backend;
  systemd = cfg.backend == "systemd";

  package = hlib.packages.harmonix.harmonix-session;
  session = lib.getExe package;

  # the users who have something to start
  users = lib.filter (user: cfg.user.implementationOf user != null) (lib.attrNames cfg.users);

  # STATE in lib.rs
  state = "/run/harmonix-sessions";

  # how login.rs is to treat sessions' cgroups, or null for not at all
  cgroups =
    if hlib.emulation.sessionCgroups then
      config.providers.session.implementations.${backend}.cgroup
    else if systemd && backend != "none" then
      "found"
    else
      null;

  # One argument per line, unquoted. An argument cannot contain a newline.
  argvFile = name: argv: pkgs.writeText name (lib.concatStringsSep "\n" argv);

  # NAME=VALUE, one per line
  settingsFile =
    name: settings:
    pkgs.writeText name (
      lib.concatStringsSep "\n" (lib.mapAttrsToList (key: value: "${key}=${toString value}") settings)
    );

  # /etc/harmonix/session, one value per file:
  #
  #   kill                      used to send a supervisor its stop signal, by name
  #   setpriv                   runs the manager as its user
  #   stop-delay                `stopDelay`
  #   start                     starts a user's manager, `%u` being their name. Without it,
  #                             harmonix-session forks the manager itself.
  #   cgroups                   what is done to a session's cgroup; see cgroup.rs
  #   cgroup-settings           the `user` group's settings, for sessions that are not in it
  #   unit-groups               top-level cgroups that hold units, not sessions, one per line
  #   rundir-count              there when pam_rundir has the runtime directory
  #   bus                       the session bus daemon, when dbus is enabled
  #   bus-environment           sets the environment of what the bus starts, by variable name
  #   bus-run                   runs a command with a bus of its own
  #   users/<name>/supervisor   `supervisor.command` for that user
  #   users/<name>/root         the user's directory, for the manager's socket and the display's variables
  #   users/<name>/stop-signal  signal that stops it; see `supervisor.stopSignal`
  #   users/<name>/stop         `supervisor.stop`, if the implementation has one
  #   users/<name>/graphical/   the lock on the user's graphical units, if they have any:
  #     open, close             `graphical.open` and `graphical.close` for that user
  #   users/<name>/variables    the user's `sessionVariables`
  #   users/<name>/log          the user's `log.command`, if any
  sessionConfig = pkgs.runCommandLocal "harmonix-session-config" { } (
    ''
      mkdir -p $out/users
      printf '%s' ${lib.getExe' pkgs.busybox "kill"} > $out/kill
      printf '%s' ${lib.getExe' pkgs.util-linux "setpriv"} > $out/setpriv
      printf '%s' ${toString cfg.user.stopDelay} > $out/stop-delay
      printf '%s\n' ${lib.escapeShellArgs hlib.emulation.unitGroups} > $out/unit-groups
    ''
    + lib.optionalString systemd ''
      # a process of a login's would be stopped with the unit the login is in
      cp ${
        argvFile "start" [
          (lib.getExe' config.init.systemd.package "systemctl")
          "start"
          "--no-block"
          "user-session@%u.service"
        ]
      } $out/start
    ''
    + lib.optionalString (cgroups != null) ''
      printf '%s' ${cgroups} > $out/cgroups
      cp ${settingsFile "cgroup-settings" (cfg.cgroups.user or { })} $out/cgroup-settings
    ''
    + lib.optionalString (backend == "none") ''
      touch $out/rundir-count
    ''
    + lib.optionalString config.services.dbus.enable ''
      cp ${
        argvFile "session-bus" [
          "${config.services.dbus.package}/bin/dbus-daemon"
          "--session"
        ]
      } $out/bus
      cp ${
        argvFile "session-bus-environment" [
          "${config.services.dbus.package}/bin/dbus-update-activation-environment"
        ]
      } $out/bus-environment
    ''
    + lib.optionalString (config.environment.graphicalSessions != { }) ''
      cp ${
        argvFile "session-bus-run" [
          "${pkgs.dbus}/bin/dbus-run-session"
          "--"
        ]
      } $out/bus-run
    ''
    + lib.concatMapStrings (
      user:
      let
        u = cfg.users.${user};
        impl = cfg.user.implementationOf user;
      in
      ''
        mkdir -p $out/users/${user}
        cp ${argvFile "supervisor-${user}" (impl.supervisor.command user)} $out/users/${user}/supervisor
        printf '%s' ${hlib.backends.userRoot user} > $out/users/${user}/root
        printf '%s' ${lib.escapeShellArg impl.supervisor.stopSignal} > $out/users/${user}/stop-signal
      ''
      + lib.optionalString (impl.supervisor.stop != null) ''
        cp ${argvFile "supervisor-stop-${user}" (impl.supervisor.stop user)} $out/users/${user}/stop
      ''
      + lib.optionalString (cfg.user.trees.${user}.graphical != [ ]) ''
        mkdir $out/users/${user}/graphical
        cp ${argvFile "graphical-open-${user}" (impl.graphical.open user)} $out/users/${user}/graphical/open
        cp ${argvFile "graphical-close-${user}" (impl.graphical.close user)} $out/users/${user}/graphical/close
      ''
      + lib.optionalString (u.sessionVariables != { }) ''
        cp ${settingsFile "session-variables-${user}" u.sessionVariables} $out/users/${user}/variables
      ''
      + lib.optionalString (u.log.command != null) ''
        cp ${argvFile "log-${user}" u.log.command} $out/users/${user}/log
      ''
    ) users
  );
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

    session = lib.mkOption {
      type = lib.types.str;
      internal = true;
      readOnly = true;
      default = session;
      description = "`harmonix-session`, for implementations.";
    };

    pam = lib.mkOption {
      type = lib.types.lines;
      internal = true;
      readOnly = true;
      # pam_exec cannot set variables, so harmonix-session writes them down for pam_env
      default = lib.optionalString (cgroups != null || users != [ ]) (
        lib.concatStringsSep "\n" (
          [ "session optional pam_exec.so quiet ${session} pam" ]
          ++ lib.concatMap (user: [
            "session [success=ignore default=1] pam_succeed_if.so quiet user = ${user}"
            "session optional pam_env.so conffile=/dev/null readenv=1 envfile=${state}/${user}/variables"
          ]) users
        )
      );
      description = "The PAM session lines that start and end a login.";
    };
  };

  config = {
    environment.etc."harmonix/session".source = sessionConfig;

    # for logins that do not go through PAM: `harmonix-session run <user> <command>...`, as root
    environment.systemPackages = [ package ];
  };
}
