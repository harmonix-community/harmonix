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

  graphical = config.environment.graphicalSessions != { };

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

  # A bare executable path, so it can be used directly as a command.
  sessionLauncher = pkgs.runCommandLocal "harmonix-graphical-session" { } ''
    ln -s ${lib.getExe' hlib.packages.harmonix.harmonix-session "harmonix-graphical-session"} $out
  '';

  implementationOf = cfg.user.implementationOf;

  # users whose backend cannot supervise a tree, as `user (backend)`
  unsupervised = lib.mapAttrsToList (user: u: "${user} (${toString u.backend})") (
    lib.filterAttrs (user: _: implementationOf user == null) cfg.users
  );

  # A session entry's `Exec=`.
  sessionCommand =
    {
      payload,
      desktopNames,
      type ? "wayland",
      log ? null,
    }:
    let
      # Before the launcher, so the payload and the user's graphical units both get them.
      # Unquoted: `Exec=` only knows double quotes, and escapeShellArgs would single-quote
      # these for their `=`. Safe while the names are plain words, which is checked.
      plain = s: builtins.match "[A-Za-z0-9_-]+" s != null;
      env =
        lib.throwIfNot (desktopNames != [ ] && lib.all plain desktopNames && plain type)
          "sessionCommand: desktopNames and type must be non-empty words of letters, digits, `-` and `_`"
          "${pkgs.busybox}/bin/env XDG_CURRENT_DESKTOP=${lib.concatStringsSep ":" desktopNames} XDG_SESSION_DESKTOP=${lib.head desktopNames} XDG_SESSION_TYPE=${type} ";
    in
    env
    + lib.escapeShellArgs (
      [ "${cfg.user.sessionLauncher}" ]
      ++ lib.optional (type == "wayland") "--wayland"
      ++ lib.optionals (log != null) [
        "--log"
        log
      ]
      ++ [ "--" ]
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
        graphical session ({option}`environment.graphicalSessions`) it has no graphical units.
      '';
    };

    user.sessionLauncher = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = sessionLauncher;
      defaultText = lib.literalMD "`harmonix-graphical-session`";
      description = ''
        What starts a compositor or window manager in a login session, and ties the user's
        graphical units to it:

        ```
        harmonix-graphical-session [--wayland] [--log <name>] -- <payload> [args...]
        ```

        In order, it:

        1. starts the payload;
        2. with `--wayland`, waits for the payload to listen on a `wayland-N` socket, and sets
           `WAYLAND_DISPLAY` to it. Another session's socket is not taken for it;
        3. if `WAYLAND_DISPLAY` or `DISPLAY` is now set, starts the user's graphical units;
        4. when the payload exits, stops them.

        The rest of the session comes with the login, through PAM: the session bus, the login
        units and {option}`providers.services.users.<name>.sessionVariables`. In a session that
        did not go through PAM, the payload runs without the user's units, with a bus of its own.

        The graphical units belong to one session at a time, the first with a display.

        The exit status is the payload's. What it leaves running is killed when the login ends.

        `--log` pipes the payload's output to the user's
        {option}`providers.services.users.<name>.log.command`, with `%n` set to that name.
        Without one, output is left where it was.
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
          log = "sway";
        }}
        ```

        `payload` is an argv. `desktopNames` is the entry's `DesktopNames=`, as a list. With
        `type` (`"wayland"`, the default, or `"x11"`), it sets `XDG_CURRENT_DESKTOP`,
        `XDG_SESSION_DESKTOP` and `XDG_SESSION_TYPE` for the whole session. `log` is the
        {option}`providers.services.user.sessionLauncher`'s `--log`, omitted when null.

        An X session has its display from the start: the display manager sets `DISPLAY`.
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
            # read. This sets them for the whole login, e.g. so `QT_QPA_PLATFORMTHEME` reaches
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
                Environment variables for this user's units and logins: at a terminal, over SSH
                and from a display manager. PAM sets them, whatever the user's shell.

                Values may reference other variables, as in `environment.d(5)`: `$NAME`,
                `''${NAME}`, `''${NAME:+text}` and `''${NAME:-text}`. Nothing else is expanded.
                Command substitutions are not run.

                PAM cannot set a value with a `#`. Units and graphical sessions still get it, and
                logins at a terminal and over SSH do not.

                `SSH_AUTH_SOCK` is not set over SSH, where it would hide a forwarded agent.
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
                {option}`environment.graphicalSessions`. A name may not also be in `units.login`.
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
    warnings =
      lib.optionals (!graphical) (
        lib.mapAttrsToList (
          user: u:
          "providers.services.users.${user}.units.graphical has units"
          + " (${lib.concatStringsSep ", " (lib.attrNames u.units.graphical)}), but no graphical"
          + " session is enabled, so they are left out. Enable a compositor or window manager, or"
          + " add the session to environment.graphicalSessions if it has no module."
        ) (lib.filterAttrs (_: u: u.units.graphical != { }) cfg.users)
      )
      ++ lib.concatLists (
        lib.mapAttrsToList (
          user: u:
          lib.concatLists (
            lib.mapAttrsToList (
              name: value:
              let
                option = "providers.services.users.${user}.sessionVariables.${name}";
              in
              lib.optional (lib.hasInfix "$(" value || lib.hasInfix "`" value) (
                "${option} contains a command substitution, which nothing evaluates: no shell runs."
                + " The value is used as written. Compute it in Nix instead."
              )
              ++ lib.optional (lib.hasInfix "#" value) (
                "${option} contains a `#`, which PAM cannot set. ${user}'s units and graphical"
                + " sessions get it, and their logins at a terminal and over SSH do not."
              )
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
