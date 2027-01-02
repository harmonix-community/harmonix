# Per-user service trees, and how a login session starts one.
#
# Each user has two trees: `login`, up for the whole session, and `graphical`, up while the
# session has a display. The session starts and stops each tree's supervisor, so the units
# inherit the session's environment, which for `graphical` includes the display.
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

  inherit (hlib.backends) userScopes userRoot;

  # `f user scope units` for every user's scopes, as one list
  concatScopes =
    f:
    lib.concatLists (
      lib.mapAttrsToList (
        user: u: lib.concatMap (scope: f user scope u.units.${scope}) userScopes
      ) cfg.users
    );

  # Requires that leave a unit's tree. A tree's supervisor cannot see system units, or the
  # user's other tree.
  crossTree = concatScopes (
    user: scope: units:
    lib.concatLists (
      lib.mapAttrsToList (
        name: unit:
        map (dep: "providers.services.users.${user}.units.${scope}.${name} -> ${dep}") (
          lib.filter (dep: !(units ? ${dep})) unit.requires
        )
      ) units
    )
  );

  # names in both of a user's trees
  inBoth = lib.concatLists (
    lib.mapAttrsToList (
      user: u:
      map (name: "providers.services.users.${user}: ${name}") (
        lib.attrNames (lib.intersectAttrs u.units.login u.units.graphical)
      )
    ) cfg.users
  );

  # What an implementation is given for one tree; see `user.treesOf`.
  treeOf = user: scope: {
    inherit user scope;
    id = "${user}-${scope}";
    root = "${userRoot user}/${scope}";
    units = lib.filterAttrs (_: unit: unit.enable) cfg.users.${user}.units.${scope};
    inherit (cfg.users.${user}) log;
  };

  # The launcher (pkgs/harmonix/crates/session-launch) reads its configuration from
  # /etc/harmonix/session-launch, one value per file:
  #
  #   kill                      coreutils' kill, used to send a stop signal
  #   bus                       the session bus daemon, when dbus is enabled
  #   unit-groups               top-level cgroups that hold units, not sessions, one per line
  #   users/<name>/variables    the user's `sessionVariables`, one NAME=VALUE per line
  #   users/<name>/log          the user's `log.command`, if any
  #
  # and for each of the user's trees, `login` and `graphical`:
  #
  #   users/<name>/<scope>/supervisor   `supervisor.command` for that tree
  #   users/<name>/<scope>/stop-signal  signal that stops it; see `supervisor.stopSignal`
  #   users/<name>/<scope>/stop         `supervisor.stop`, if the implementation has one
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
      + lib.optionalString (impl != null) (
        lib.concatMapStrings (
          tree:
          let
            dir = "$out/users/${user}/${tree.scope}";
            stop = if impl.supervisor.stop == null then null else impl.supervisor.stop tree;
          in
          ''
            mkdir -p ${dir}
            cp ${argvFile "supervisor-${tree.id}" (impl.supervisor.command tree)} ${dir}/supervisor
            printf '%s' ${lib.escapeShellArg impl.supervisor.stopSignal} > ${dir}/stop-signal
          ''
          + lib.optionalString (stop != null) ''
            cp ${argvFile "supervisor-stop-${tree.id}" stop} ${dir}/stop
          ''
        ) (cfg.user.treesOf user)
      )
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
        The implementation supervising users' units, or null for none. Each user's session
        starts its own instance. A user follows it unless
        {option}`providers.services.users.<name>.backend` says otherwise.

        It may differ from {option}`providers.services.backend`. Only implementations that can
        run as a user are accepted.
      '';
    };

    user.implementations = lib.mkOption {
      internal = true;
      default = { };
      description = ''
        What each implementation with a per-user mode does for a user's trees, by implementation
        name. Set by the implementation when imported, not by a machine. An implementation not
        listed cannot supervise a user's trees.

        Each function takes a tree, as in {option}`providers.services.user.treesOf`. An
        implementation that runs one manager per user starts it for the `login` tree, and adds
        the `graphical` tree's units to it.
      '';
      type = lib.types.attrsOf (
        lib.types.submodule {
          options.supervisor.command = lib.mkOption {
            type = lib.types.functionTo (lib.types.listOf lib.types.str);
            description = ''
              Given a tree, the argv of its supervisor. Executed directly, without a shell.

              Run by {option}`providers.services.user.sessionLauncher` as the user, inside the
              session. It must stay in the foreground.
            '';
          };

          options.supervisor.stopSignal = lib.mkOption {
            type = lib.types.str;
            default = "TERM";
            example = "HUP";
            description = ''
              Signal the launcher sends the supervisor when the session ends. runit needs `HUP`:
              on `TERM`, `runsvdir` exits and leaves its services running.

              The launcher sends SIGKILL if the process is still running five seconds later.
            '';
          };

          options.supervisor.stop = lib.mkOption {
            type = with lib.types; nullOr (functionTo (nullOr (listOf str)));
            default = null;
            description = ''
              Given a tree, a command that stops its supervisor. Run as the user when the session
              ends, instead of sending {option}`supervisor.stopSignal`. Null for a tree that the
              signal stops.

              Needed when the launcher's child is not the supervisor itself, as with systemd. The
              launcher still sends SIGKILL to its child after five seconds.
            '';
          };

          options.status = lib.mkOption {
            type = with lib.types; nullOr (functionTo str);
            default = null;
            description = ''
              Given a tree, a command printing its units in the format of
              {option}`providers.services.ctl.status`.
            '';
          };

          options.ctl = lib.mkOption {
            type = with lib.types; nullOr (functionTo str);
            default = null;
            description = ''
              Given a tree, the command that controls it. It takes a subcommand and a unit name,
              as `dinitctl` does.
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
      default = backend: lib.filterAttrs (_: u: u.backend == backend) cfg.users;
      description = ''
        Given an implementation's name, the users whose trees it supervises, as in
        {option}`providers.services.users`. For implementations.
      '';
    };

    user.treesOf = lib.mkOption {
      type = with lib.types; functionTo (listOf attrs);
      readOnly = true;
      internal = true;
      default =
        user: lib.filter (tree: tree.scope == "login" || tree.units != { }) (map (treeOf user) userScopes);
      description = ''
        Given a user, their trees: `login`, and `graphical` if it has units. Each has

        - `user` and `scope`, and `id`, `<user>-<scope>`, unique to the tree;
        - `root`, the directory for its state, which belongs to the user;
        - `units`, the enabled ones, and `log`, the user's.
      '';
    };

    user.treesBy = lib.mkOption {
      type = with lib.types; functionTo (listOf attrs);
      readOnly = true;
      internal = true;
      default = backend: lib.concatMap cfg.user.treesOf (lib.attrNames (cfg.user.usersOf backend));
      description = ''
        Given an implementation's name, every tree it supervises. For implementations.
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

        1. starts a session bus, if {option}`services.dbus.enable` is set and there is none;
        2. starts the supervisor of the user's `login` tree;
        3. starts the payload;
        4. runs `--session-env` until it succeeds, and exports the `NAME=VALUE` lines it prints;
        5. starts the supervisor of the user's `graphical` tree, if it has units and
           `WAYLAND_DISPLAY` or `DISPLAY` is set;
        6. when the payload exits, stops the `graphical` tree, the `login` tree, then the bus.

        The exit status is the payload's.

        - `--user` defaults to the user the launcher runs as.
        - `--log` pipes the payload's, supervisors' and bus's output to the user's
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
        Per-user service trees. They start and stop with the user's session.

        Each user has two: `units.login` and `units.graphical`. A user's units may only require
        units in the same tree. A tree's supervisor cannot see system units, or the other tree.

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
                Environment variables for this user's whole session: the payload, the
                supervisors, and everything they start. Set before any of them starts.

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
                They start with the session, before its payload. See
                {option}`providers.services.units`.
              '';
            };

            options.units.graphical = lib.mkOption {
              inherit (options.providers.services.units) type;
              default = { };
              description = ''
                This user's units that need a display, such as a bar or a notification daemon.
                They start once the compositor is ready, with `WAYLAND_DISPLAY` or `DISPLAY` set,
                and stop when it exits. A session without a display does not start them. See
                {option}`providers.services.units`.

                A name may be in only one of `units.login` and `units.graphical`.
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
                unit opts out with its `log`. A session started with `--log` gets one too, with
                `%n` replaced with that name, for the payload's, the supervisor's and the session
                bus's output.

                `null` leaves output where it was: the user's supervisor's, and the session's in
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

    # command substitutions in session variables are kept as literal text
    warnings = lib.concatLists (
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
        assertion = crossTree == [ ];
        message = ''
          These requires name units outside their tree, which its supervisor cannot see:
          ${lib.concatStringsSep "\n" crossTree}

          Require units in the same tree only. `units.login` and `units.graphical` are separate
          trees. Anything a tree needs from the system must be running before the session starts.
        '';
      }

      # initctl, loggers and the managers shared by both trees name a unit by user and name
      {
        assertion = inBoth == [ ];
        message = ''
          These units are in both `units.login` and `units.graphical`:
          ${lib.concatStringsSep "\n" inBoth}

          Keep each in one of them.
        '';
      }

      # nothing would run a shutdown unit in a user's tree
      (
        let
          steps = concatScopes (
            user: scope: units:
            map (name: "providers.services.users.${user}.units.${scope}.${name}") (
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
