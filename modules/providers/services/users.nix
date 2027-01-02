# Per-user service trees.
#
# Each user's units run under that user's own supervisor, which their service manager starts at
# their first login and stops after their last logout; see login.nix.
#
# A user's graphical units are behind a lock: their supervisor knows them but leaves them down.
# A session has the manager open it once it has a display, and close it when it ends. Only a user
# with graphical units, on a machine with a graphical session, has one.
{
  config,
  options,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.providers.services;

  # a user's logger from providers.logging, or null
  userLogger = config.providers.logging.lib.userCommand;

  # `f user group units` for each user's `login` and `graphical` units, as one list
  concatGroups =
    f:
    lib.concatLists (
      lib.mapAttrsToList (
        user: u: f user "login" u.units.login ++ f user "graphical" u.units.graphical
      ) cfg.users
    );

  # Requires a unit cannot have: one outside the user's tree, as the user's supervisor cannot see
  # system units, or a login unit's on a graphical one, which may never start.
  badRequires = concatGroups (
    user: group: units:
    let
      visible = cfg.users.${user}.units.login // units;
    in
    lib.concatLists (
      lib.mapAttrsToList (
        name: unit:
        map (dep: "providers.services.users.${user}.units.${group}.${name} -> ${dep}") (
          lib.filter (dep: !(visible ? ${dep})) unit.requires
        )
      ) units
    )
  );

  # names that are both a login and a graphical unit
  inBoth = lib.concatLists (
    lib.mapAttrsToList (
      user: u:
      map (name: "providers.services.users.${user}: ${name}") (
        lib.attrNames (lib.intersectAttrs u.units.login u.units.graphical)
      )
    ) cfg.users
  );

  graphical = config.providers.graphical.enable;

  # where the manager writes the display's variables, for the graphical units
  displayEnv = user: "${hlib.backends.userRoot user}/graphical.env";

  # A graphical unit that reads the display's variables when it starts: its supervisor was
  # running before there was one.
  withDisplay =
    user: name: unit:
    let
      kind = hlib.units.kindOf unit;
      v = hlib.units.variantOf unit;

      wrap =
        what: command:
        toString (
          hlib.shell.write what ''
            if [ -r ${displayEnv user} ]; then . ${displayEnv user}; fi
            ${lib.optionalString (kind == "service") "exec "}${command} "$@"
          ''
        );

      check = v.readiness.waitFor.check.command or null;
    in
    # refused by an assertion, which needs to be reached
    if kind == "shutdown" then
      unit
    else
      unit
      // {
        type.${kind} =
          v
          // {
            command = wrap "${name}-with-display" v.command;
          }
          // lib.optionalAttrs (check != null) {
            readiness.waitFor.check = v.readiness.waitFor.check // {
              command = wrap "${name}-ready-with-display" check;
            };
          };
      };

  # One user's units as their supervisor sees them; see `user.trees`.
  treeOf =
    user: u:
    let
      behindLock = lib.optionalAttrs graphical u.units.graphical;
    in
    {
      inherit (u) backend log;
      units = u.units.login // lib.mapAttrs (withDisplay user) behindLock;
      graphical = lib.attrNames (lib.filterAttrs (_: unit: unit.enable) behindLock);
    };

  # The launcher (pkgs/harmonix/crates/session-launch) reads its configuration from
  # /etc/harmonix/session-launch, one value per file:
  #
  #   kill                      coreutils' kill, used to send a stop signal
  #   bus                       the session bus daemon, when dbus is enabled
  #   bus-environment           sets the environment of what the bus starts, by variable name
  #   users/<name>/supervisor   `supervisor.command` for that user
  #   users/<name>/root         the user's directory, for the manager's socket and the display's variables
  #   users/<name>/stop-signal  signal that stops it; see `supervisor.stopSignal`
  #   users/<name>/stop         `supervisor.stop`, if the implementation has one
  #   users/<name>/graphical/   the lock on the user's graphical units, if they have any:
  #     open, close             `graphical.open` and `graphical.close` for that user
  #   users/<name>/variables    the user's `sessionVariables`, one NAME=VALUE per line
  #   users/<name>/log          the user's `log.command`, if any
  #   unit-groups               top-level cgroups that hold units, not sessions, one per line
  launcherPackage = hlib.packages.harmonix.harmonix-session-launch;

  implementationOf = cfg.user.implementationOf;

  # users whose backend cannot supervise a tree, as `user (backend)`
  unsupervised = lib.mapAttrsToList (user: u: "${user} (${toString u.backend})") (
    lib.filterAttrs (user: _: implementationOf user == null) cfg.users
  );

  # One NAME=VALUE per line. The launcher expands variable references, not commands.
  variablesFile =
    vars:
    pkgs.writeText "session-variables" (
      lib.concatStringsSep "\n" (lib.mapAttrsToList (name: value: "${name}=${value}") vars)
    );

  # One argument per line, unquoted. An argument cannot contain a newline.
  argvFile = name: argv: pkgs.writeText name (lib.concatStringsSep "\n" argv);

  launcherConfig = pkgs.runCommandLocal "session-launch-config" { } (
    ''
      mkdir -p $out/users
      printf '%s' ${lib.getExe' pkgs.busybox "kill"} > $out/kill
      printf '%s\n' ${lib.escapeShellArgs hlib.emulation.unitGroups} > $out/unit-groups
    ''
    # The session bus. The launcher adds the remaining flags.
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
    + lib.concatMapStrings (
      user:
      let
        u = cfg.users.${user};
        impl = implementationOf user;
      in
      ''
        mkdir -p $out/users/${user}
      ''
      + lib.optionalString (impl != null) ''
        cp ${argvFile "supervisor-${user}" (impl.supervisor.command user)} $out/users/${user}/supervisor
        printf '%s' ${hlib.backends.userRoot user} > $out/users/${user}/root
        printf '%s' ${lib.escapeShellArg impl.supervisor.stopSignal} > $out/users/${user}/stop-signal
      ''
      + lib.optionalString (impl != null && impl.supervisor.stop != null) ''
        cp ${argvFile "supervisor-stop-${user}" (impl.supervisor.stop user)} $out/users/${user}/stop
      ''
      + lib.optionalString (impl != null && cfg.user.trees.${user}.graphical != [ ]) ''
        mkdir $out/users/${user}/graphical
        cp ${argvFile "graphical-open-${user}" (impl.graphical.open user)} $out/users/${user}/graphical/open
        cp ${argvFile "graphical-close-${user}" (impl.graphical.close user)} $out/users/${user}/graphical/close
      ''
      + lib.optionalString (u.sessionVariables != { }) ''
        cp ${variablesFile u.sessionVariables} $out/users/${user}/variables
      ''
      + lib.optionalString (u.log.command != null) ''
        cp ${argvFile "log-${user}" u.log.command} $out/users/${user}/log
      ''
    ) (lib.attrNames cfg.users)
  );

  # A bare executable path, so it can be used directly as a command.
  launcher = pkgs.runCommandLocal "session-launch" { } ''
    ln -s ${lib.getExe launcherPackage} $out
  '';

  # Finds the compositor's `wayland-N` socket. Compositors pick the first free N, so it is
  # looked up, and its absence means the compositor is not ready. `*.*` skips the lock files.
  # Takes the first in glob order, which is wrong if the user has two graphical sessions.
  waylandSessionEnv = hlib.shell.write "wayland-session-env" ''
    [ -n "''${XDG_RUNTIME_DIR:-}" ] || exit 1

    socket=
    for s in "$XDG_RUNTIME_DIR"/wayland-*; do
      case ''${s##*/} in
        *.*) continue ;;
      esac
      [ -e "$s" ] || continue
      socket=''${s##*/}
      break
    done

    [ -n "$socket" ] || exit 1

    echo "WAYLAND_DISPLAY=$socket"
  '';

  # A session entry's `Exec=`: through the launcher when user trees exist, otherwise
  # `dbus-run-session`.
  sessionCommand =
    {
      payload,
      desktopNames,
      type ? "wayland",
      sessionEnv ? null,
      log ? null,
    }:
    let
      # Before the launcher, so the payload and the user's supervisor both inherit them.
      # Unquoted: `Exec=` only knows double quotes, and escapeShellArgs would single-quote
      # these for their `=`. Safe while the names are plain words, which is checked.
      plain = s: builtins.match "[A-Za-z0-9_-]+" s != null;
      env =
        lib.throwIfNot (desktopNames != [ ] && lib.all plain desktopNames && plain type)
          "sessionCommand: desktopNames and type must be non-empty words of letters, digits, `-` and `_`"
          "${pkgs.busybox}/bin/env XDG_CURRENT_DESKTOP=${lib.concatStringsSep ":" desktopNames} XDG_SESSION_DESKTOP=${lib.head desktopNames} XDG_SESSION_TYPE=${type} ";
    in
    if cfg.users != { } then
      env
      + lib.escapeShellArgs (
        [ "${launcher}" ]
        ++ lib.optionals (log != null) [
          "--log"
          log
        ]
        ++ lib.optionals (sessionEnv != null) [
          "--session-env"
          "${sessionEnv}"
        ]
        ++ [ "--" ]
        ++ payload
      )
    else
      env
      + lib.escapeShellArgs (
        [
          "${pkgs.dbus}/bin/dbus-run-session"
          "--"
        ]
        ++ payload
      );
in
{
  options.providers.services = {
    user.backend = lib.mkOption {
      # each implementation with a per-user mode adds its name
      type = lib.types.nullOr (lib.types.enum [ ]);
      default = null;
      description = ''
        The implementation supervising users' units, or null for none. Each user has their own
        instance, from their first login to their last logout. A user follows it unless
        {option}`providers.services.users.<name>.backend` says otherwise.

        It may differ from {option}`providers.services.backend`. Only implementations that can
        run as a user are accepted.
      '';
    };

    user.implementations = lib.mkOption {
      internal = true;
      default = { };
      description = ''
        What each implementation with a per-user mode does for a user's tree, by implementation
        name. Set by the implementation when imported, not by a machine. An implementation not
        listed cannot supervise a user's tree.
      '';
      type = lib.types.attrsOf (
        lib.types.submodule {
          options.supervisor.command = lib.mkOption {
            type = lib.types.functionTo (lib.types.listOf lib.types.str);
            description = ''
              Given a username, the argv of that user's supervisor. Executed directly, without a
              shell.

              Run by the user's service manager, as the user. It must stay in the foreground.
            '';
          };

          options.supervisor.stopSignal = lib.mkOption {
            type = lib.types.str;
            default = "TERM";
            example = "HUP";
            description = ''
              Signal the manager sends the supervisor after the last session ends. runit needs `HUP`:
              on `TERM`, `runsvdir` exits and leaves its services running.

              The manager sends SIGKILL if the process is still running five seconds later.
            '';
          };

          options.supervisor.stop = lib.mkOption {
            type = with lib.types; nullOr (functionTo (listOf str));
            default = null;
            description = ''
              Given a username, a command that stops that user's supervisor. Run as the user after
              the last session ends, instead of sending {option}`supervisor.stopSignal`.

              Needed when the manager's child is not the supervisor itself, as with systemd. The
              manager still sends SIGKILL to its child after five seconds.
            '';
          };

          options.graphical.open = lib.mkOption {
            type = with lib.types; functionTo (listOf str);
            description = ''
              Given a username, a command that starts that user's graphical units, which their
              supervisor leaves down. Run as the user once a session has a display. It waits for
              the supervisor to be up, and may return before the units are ready. It fails if
              units could not be started.

              The units are `graphical` in {option}`providers.services.user.trees`. Not used when
              there are none.
            '';
          };

          options.graphical.close = lib.mkOption {
            type = with lib.types; functionTo (listOf str);
            description = ''
              Given a username, a command that stops that user's graphical units and returns once
              they have stopped. {option}`graphical.open` may be run again after it.
            '';
          };

          options.status = lib.mkOption {
            type = with lib.types; nullOr (functionTo str);
            default = null;
            description = ''
              Given a user, a command printing that user's units in the format of
              {option}`providers.services.ctl.status`.
            '';
          };

          options.ctl = lib.mkOption {
            type = with lib.types; nullOr (functionTo str);
            default = null;
            description = ''
              Given a user, the command that controls that user's tree. It takes a subcommand and
              a unit name, as `dinitctl` does.
            '';
          };
        }
      );
    };

    user.implementationOf = lib.mkOption {
      type = with lib.types; functionTo (nullOr attrs);
      readOnly = true;
      internal = true;
      default = user: cfg.user.implementations.${cfg.users.${user}.backend or ""} or null;
      description = ''
        Given a user, the implementation supervising their tree, from
        {option}`providers.services.user.implementations`, or null.
      '';
    };

    user.usersOf = lib.mkOption {
      type = with lib.types; functionTo attrs;
      readOnly = true;
      internal = true;
      default = backend: lib.filterAttrs (_: u: u.backend == backend) cfg.user.trees;
      description = ''
        Given an implementation's name, the users whose trees it supervises, as in
        {option}`providers.services.user.trees`. For implementations.
      '';
    };

    user.trees = lib.mkOption {
      type = lib.types.attrsOf lib.types.attrs;
      readOnly = true;
      internal = true;
      default = lib.mapAttrs treeOf cfg.users;
      description = ''
        Each user's tree, as their supervisor is given it. `units` has the login and the graphical
        units, and `graphical` the names of those to leave down until `graphical.open`. Without a
        graphical session ({option}`providers.graphical.enable`) it has no graphical units.
      '';
    };

    user.sessionLauncher = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = launcher;
      defaultText = lib.literalMD "a generated binary";
      description = ''
        What a login session runs instead of running its payload directly:

        ```
        sessionLauncher [--user <name>] [--session-env <program>] [--log <name>] -- <payload> [args...]
        ```

        In order, it:

        1. joins the user's service manager, which PAM started at login, and with it the session
           bus and the login units;
        2. starts the payload;
        3. runs `--session-env` until it succeeds, and exports the `NAME=VALUE` lines it prints;
        4. if `WAYLAND_DISPLAY` or `DISPLAY` is now set, starts the user's graphical units;
        5. when the payload exits, stops the graphical units.

        A session that did not go through PAM may find no manager. It starts one, and stops it
        when it ends.

        A user's sessions share one manager, one bus and the login units. The graphical units
        belong to one session at a time, the first with a display.

        The exit status is the payload's.

        - `--user` defaults to the user the launcher runs as.
        - `--log` pipes the payload's output to the user's
          {option}`providers.services.users.<name>.log.command`, with `%n` set to that name.
          Without one, output is left where it was.
        - `--session-env` is a program run with no arguments, e.g.
          {option}`providers.services.user.waylandSessionEnv`.
      '';
    };

    user.sessionCommand = lib.mkOption {
      type = with lib.types; functionTo str;
      readOnly = true;
      default = sessionCommand;
      defaultText = lib.literalMD "a function building a session entry's `Exec=`";
      description = ''
        Builds the `Exec=` line for a session entry (a `.desktop` file in
        `share/wayland-sessions` or `share/xsessions`):

        ```nix
        Exec=''${config.providers.services.user.sessionCommand {
          payload = [ (lib.getExe cfg.package) ];
          desktopNames = [ "sway" "wlroots" ];
          sessionEnv = config.providers.services.user.waylandSessionEnv;
          log = "sway";
        }}
        ```

        `payload` is an argv. `desktopNames` is the entry's `DesktopNames=`, as a list. With
        `type` (`"wayland"`, the default, or `"x11"`), it sets `XDG_CURRENT_DESKTOP`,
        `XDG_SESSION_DESKTOP` and `XDG_SESSION_TYPE` for the whole session. `sessionEnv` and
        `log` map to the launcher's `--session-env` and `--log`, and are omitted when null.

        With {option}`providers.services.users` set, the payload runs under the session
        launcher. Otherwise it runs under `dbus-run-session`, and `sessionEnv` and `log` are
        ignored.

        X sessions need no `sessionEnv`: the display manager sets `DISPLAY` beforehand.
      '';
    };

    user.waylandSessionEnv = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = waylandSessionEnv;
      defaultText = lib.literalMD "a generated script";
      description = ''
        A `--session-env` for Wayland compositors. It succeeds once a `wayland-N` socket exists
        in `$XDG_RUNTIME_DIR`, and prints `WAYLAND_DISPLAY`.

        It takes the lowest-numbered socket, so it is only correct while the user has one
        graphical session.
      '';
    };

    users = lib.mkOption {
      default = { };
      description = ''
        Per-user service trees. A user's starts at their first login, at a terminal, over SSH or
        from a display manager, and stops {option}`providers.services.user.stopDelay` seconds
        after their last logout.

        A user's units are `units.login` or `units.graphical`, under one supervisor. They may
        only require each other: the user's supervisor cannot see system units. A login unit
        cannot require a graphical one.

        For a system unit that runs as a user, use {option}`providers.services.units` with
        `user` set.
      '';
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, config, ... }:
          {
            options.backend = lib.mkOption {
              inherit (options.providers.services.user.backend) type;
              default = cfg.user.backend;
              defaultText = lib.literalExpression "config.providers.services.user.backend";
              description = ''
                The implementation supervising this user's units. Only implementations that can
                run as a user are accepted.
              '';
            };

            # Without systemd's user manager, home-manager's environment.d variables are never
            # read. This sets them for the whole session, e.g. so `QT_QPA_PLATFORMTHEME` reaches
            # apps the compositor starts.
            options.sessionVariables = lib.mkOption {
              # accepts home-manager's int and path values, e.g. XCURSOR_SIZE = 32
              type = lib.types.attrsOf (
                lib.types.coercedTo lib.types.int builtins.toString (
                  lib.types.coercedTo lib.types.path builtins.toString lib.types.str
                )
              );
              default = { };
              example = {
                QT_QPA_PLATFORMTHEME = "qt5ct";
              };
              description = ''
                Environment variables for this user's units, and for the sessions the session
                launcher starts: the payload and everything it starts. A login shell at a terminal
                or over SSH does not get them.

                Values may reference other variables, as in `environment.d(5)`: `$NAME`,
                `''${NAME}`, `''${NAME:+text}` and `''${NAME:-text}`. Nothing else is expanded.
                Command substitutions are not run.
              '';
            };

            options.units.login = lib.mkOption {
              inherit (options.providers.services.units) type;
              default = { };
              description = ''
                This user's units that need no display, such as an ssh agent or a sound server.
                They start at the user's first login, of any kind, and stop after their last
                logout. See {option}`providers.services.units`.

                They belong to no session in particular. They get the environment PAM set up for
                the login, and {option}`providers.services.users.<name>.sessionVariables`. A
                session manager does not count them as part of a session, so neither does polkit.
              '';
            };

            options.units.graphical = lib.mkOption {
              inherit (options.providers.services.units) type;
              default = { };
              description = ''
                This user's units that need a display, such as a bar or a notification daemon.
                They start once the session has one, with `WAYLAND_DISPLAY` or `DISPLAY` set, and
                stop when it ends. They may require login units. See
                {option}`providers.services.units`.

                Left out on a machine without a graphical session; see
                {option}`providers.graphical.sessions`. A name may not also be in `units.login`.
              '';
            };

            options.log.command = lib.mkOption {
              type = with lib.types; nullOr (listOf str);
              default = userLogger name;
              defaultText = lib.literalMD ''
                this user's logger from {option}`providers.logging`, or `null` when it has none
              '';
              example = [
                "s6-log"
                "T"
                "/home/alice/.local/state/log/%n"
              ];
              description = ''
                The program this user's output is piped to, as an argv, run as this user. It
                reads stdout and stderr, merged, on its standard input.

                Each of the user's units gets its own, with `%n` replaced with the unit's name. A
                unit opts out with its `log`. The user's service manager gets one as `manager`,
                for its own output, the supervisor's and the session bus's. A session started with
                `--log` gets one too, with `%n` replaced with that name.

                `null` leaves output where it was: the units' on the console, and the session's in
                the display manager's log.
              '';
            };

            options.log.commands = lib.mkOption {
              type = with lib.types; attrsOf (nullOr (listOf str));
              readOnly = true;
              internal = true;
              default = lib.mapAttrs (
                name: unit:
                if unit.log && config.log.command != null then
                  map (lib.replaceStrings [ "%n" ] [ name ]) config.log.command
                else
                  null
              ) (config.units.login // config.units.graphical);
              description = "Each of this user's units' logger argv, or null. For implementations.";
            };
          }
        )
      );
    };
  };

  config = {
    environment.etc = lib.mkIf (cfg.users != { }) {
      "harmonix/session-launch".source = launcherConfig;
    };

    providers.services.units = hlib.backends.userRootUnits cfg.users;

    # command substitutions in session variables are kept as literal text
    warnings =
      lib.optionals (!graphical) (
        lib.mapAttrsToList (
          user: u:
          "providers.services.users.${user}.units.graphical has units"
          + " (${lib.concatStringsSep ", " (lib.attrNames u.units.graphical)}), but no graphical"
          + " session is enabled, so they are left out. Enable a compositor or window manager, or"
          + " add the session to providers.graphical.sessions if it has no module."
        ) (lib.filterAttrs (_: u: u.units.graphical != { }) cfg.users)
      )
      ++ lib.concatLists (
        lib.mapAttrsToList (
          user: u:
          lib.mapAttrsToList
            (
              name: _:
              "providers.services.users.${user}.sessionVariables.${name} contains a command"
              + " substitution, which the session launcher does not evaluate - there is no shell in"
              + " it. The value is used as written. Compute it in Nix instead."
            )
            (
              lib.filterAttrs (
                _: value: lib.hasInfix "$(" (toString value) || lib.hasInfix "`" (toString value)
              ) u.sessionVariables
            )
        ) cfg.users
      );

    assertions = [
      {
        assertion = unsupervised == [ ];
        message = ''
          providers.services.users declares trees nothing can supervise, by user (backend):
          ${lib.concatStringsSep ", " unsupervised}

          `null` means neither providers.services.user.backend nor the user's
          providers.services.users.<name>.backend is set. Set one, or use
          providers.services.units with `user` to run system units as a user.
        '';
      }

      {
        assertion = badRequires == [ ];
        message = ''
          These requires name units the unit cannot wait for:
          ${lib.concatStringsSep "\n" badRequires}

          A user's login units may require only each other, and their graphical units both kinds.
          The user's supervisor cannot see system units: anything needed from the system must be
          running before the user logs in.
        '';
      }

      # they are one tree, so a name is one unit
      {
        assertion = inBoth == [ ];
        message = ''
          These are in both `units.login` and `units.graphical`:
          ${lib.concatStringsSep "\n" inBoth}

          Keep each in one of them.
        '';
      }

      # nothing would run a shutdown unit in a user's tree
      (
        let
          steps = concatGroups (
            user: group: units:
            map (name: "providers.services.users.${user}.units.${group}.${name}") (
              lib.attrNames (lib.filterAttrs (_: unit: unit.type ? shutdown) units)
            )
          );
        in
        {
          assertion = steps == [ ];
          message = ''
            A user's tree cannot hold shutdown units:
            ${lib.concatStringsSep "\n" steps}
          '';
        }
      )
    ];
  };
}
