# A providers.services implementation backed by OpenRC, with openrc-init as PID 1.
#
# Dependencies are `need`. OpenRC has no readiness protocol, so waitFor is polled in
# `start_post`. Every unit is in the `default` runlevel.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.providers.services;

  bootSide = hlib.shutdown.bootSideOf cfg.units;

  # Shutdown units stay out of `default`, which starts at boot. They run as one script in the
  # `shutdown` runlevel, after everything else has stopped.
  shutdownScript = hlib.shutdown.scriptFor cfg;

  openrc = config.init.openrc.package;

  inherit
    (import ./tree.nix {
      inherit
        pkgs
        lib
        hlib
        openrc
        ;
    })
    runscriptFor
    ;
  inherit (hlib.units) kindOf;
  inherit (hlib.backends) userRoot;
  rm = lib.getExe' pkgs.busybox "rm";

  # The running generation's runscripts. During a switch /etc/init.d already holds the new
  # generation, and lacks the scripts of removed units, which are needed to stop them.
  runUnits = "/run/openrc-units";

  systemScope = {
    units = bootSide;
    logCommands = cfg.log.commands;
    cgroups = { };
  };

  initd = pkgs.runCommand "openrc-init.d" { } (
    ''
      mkdir -p $out
    ''
    + lib.concatStrings (
      lib.mapAttrsToList (name: unit: ''
        install -m 0755 ${runscriptFor systemScope name unit} $out/${name}

        # fingerprint, for reference; switch reads the /run copy
        printf '\n# fingerprint: %s\n' ${cfg.switch.fingerprints.${name}} >> $out/${name}
      '') bootSide
    )
    + lib.optionalString (shutdownScript != null) ''
      install -m 0755 ${shutdownRunscript} $out/providers-services-shutdown
    ''
  );

  # Runs the shutdown script in the `shutdown` runlevel. Not a unit.
  shutdownRunscript = pkgs.writeScript "openrc-providers-services-shutdown" ''
    #!${openrc}/bin/openrc-run

    description='the shutdown units, in order'

    depend() {
      :
    }

    start() {
      ${shutdownScript}
    }

    stop() {
      return 0
    }
  '';

  # every unit is in `default`; ordering comes from `need`
  runlevels = pkgs.runCommand "openrc-runlevels" { } (
    ''
      mkdir -p $out/default $out/sysinit $out/boot $out/shutdown
    ''
    + lib.concatStrings (
      lib.mapAttrsToList (name: _: ''
        ln -s /etc/init.d/${name} $out/default/${name}
      '') bootSide
    )
    + lib.optionalString (shutdownScript != null) ''
      ln -s /etc/init.d/providers-services-shutdown $out/shutdown/providers-services-shutdown
    ''
  );

  # ---- the user scope ----
  #
  # `openrc --user` reads its init.d, runlevels and rc.conf from `$XDG_CONFIG_HOME/rc`, and keeps
  # its state in `$XDG_RUNTIME_DIR/openrc`. The session links the first to a generated tree,
  # replacing whatever is there.
  #
  # That is one OpenRC per user, so a user's trees are runlevels of it: `default` has the login
  # units, and `graphical` has those and the graphical ones.

  # the session's XDG directories, for ctl and status, which may run outside it
  userEnv = user: "${userRoot user}/env";

  # exists once the `default` runlevel is up, which `graphical` must wait for
  userUp = user: "${userRoot user}/up";

  userRc =
    user:
    pkgs.runCommand "openrc-user-rc-${user}" { } (
      ''
        mkdir -p $out/init.d $out/runlevels/boot $out/runlevels/default $out/runlevels/graphical \
          $out/runlevels/shutdown

        # Pass the session's environment through. Start services in parallel, as the system does.
        cat > $out/rc.conf <<'EOF'
        rc_env_allow="*"
        rc_parallel="YES"
        EOF
      ''
      + lib.concatMapStrings (
        tree:
        let
          scope = {
            inherit (tree) units;
            logCommands = tree.log.commands;
            cgroups = { inherit (tree) user scope; };
          };
        in
        lib.concatStrings (
          lib.mapAttrsToList (
            name: unit:
            ''
              install -m 0755 ${runscriptFor scope name unit} $out/init.d/${name}
              ln -s $out/init.d/${name} $out/runlevels/graphical/${name}
            ''
            + lib.optionalString (tree.scope == "login") ''
              ln -s $out/init.d/${name} $out/runlevels/default/${name}
            ''
          ) tree.units
        )
      ) (cfg.user.treesOf user)
    );

  # One session per user runs the tree: OpenRC's state is per user, not per session.
  userSupervisor =
    tree: (if tree.scope == "graphical" then graphicalSupervisor else loginSupervisor) tree.user;

  # Keeps the calling script running until TERM: openrc exits once the units are up, and
  # supervise-daemon keeps them running.
  hold = ''
    while :; do
      ${lib.getExe' pkgs.busybox "sleep"} infinity &
      wait $!
    done
  '';

  # Moves the user's OpenRC to the `graphical` runlevel, and back on TERM. The units get this
  # process's environment, which has the display.
  graphicalSupervisor =
    user:
    toString (
      hlib.shell.write "openrc-user-graphical-${user}" ''
        inherited=''${PATH-}
        export PATH=${
          lib.makeBinPath [
            openrc
            pkgs.busybox
          ]
        }:$PATH

        exec 9>${userRoot user}/graphical/lock
        if ! flock -n 9; then
          echo "openrc: ${user}'s graphical services already run in another session" >&2
          exit 1
        fi

        # its `default` runlevel first: two openrc runs at once would race over the same state
        until [ -e ${userUp user} ]; do sleep 0.1; done
        . ${userEnv user}
        export HOME=${lib.escapeShellArg config.users.users.${user}.home}

        export PATH=${lib.makeBinPath [ openrc ]}''${inherited:+:$inherited}

        trap 'openrc --user default; kill $! 2>/dev/null; exit 0' TERM

        openrc --user graphical || echo "openrc: some of ${user}'s graphical units failed to start" >&2

        ${hold}
      ''
    );

  loginSupervisor =
    user:
    toString (
      hlib.shell.write "openrc-user-supervisor-${user}" ''
        inherited=''${PATH-}
        export PATH=${
          lib.makeBinPath [
            openrc
            pkgs.busybox
          ]
        }:$PATH

        exec 9>${userRoot user}/lock
        if ! flock -n 9; then
          echo "openrc: ${user}'s services already run in another session" >&2
          exit 1
        fi

        # outside a login session there may be no runtime directory
        export XDG_RUNTIME_DIR=''${XDG_RUNTIME_DIR:-${userRoot user}}
        # the user's own home, not whatever HOME the session was started with
        export HOME=${lib.escapeShellArg config.users.users.${user}.home}
        export XDG_CONFIG_HOME=''${XDG_CONFIG_HOME:-$HOME/.config}
        # each value single-quoted, its own quotes escaped
        quote() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\'''/g")"; }
        printf 'export XDG_RUNTIME_DIR=%s XDG_CONFIG_HOME=%s\n' \
          "$(quote "$XDG_RUNTIME_DIR")" "$(quote "$XDG_CONFIG_HOME")" > ${userEnv user}

        mkdir -p "$XDG_CONFIG_HOME"
        rm -rf "$XDG_CONFIG_HOME/rc"
        ln -s ${userRc user} "$XDG_CONFIG_HOME/rc"

        # the last session's state, or openrc would take its units as started
        rm -rf "$XDG_RUNTIME_DIR/openrc" ${userUp user}

        # units inherit this PATH: openrc only, which its runscripts call
        export PATH=${lib.makeBinPath [ openrc ]}''${inherited:+:$inherited}

        trap 'openrc --user shutdown; ${rm} -f ${userEnv user} ${userUp user}; kill $! 2>/dev/null; exit 0' TERM

        openrc --user default || echo "openrc: some of ${user}'s units failed to start" >&2
        : > ${userUp user}

        ${hold}
      ''
    );

  # `<verb> <unit>`, as the user: run as root, rc-service would leave root-owned state behind
  userCtl =
    user:
    toString (
      hlib.shell.write "openrc-user-ctl-${user}" ''
        if [ "$(${lib.getExe' pkgs.busybox "id"} -u)" = 0 ]; then
          exec ${lib.getExe' pkgs.util-linux "runuser"} -u ${user} -- "$0" "$@"
        fi
        if [ ! -e ${userEnv user} ]; then
          echo "openrc: ${user} has no running session" >&2
          exit 1
        fi
        . ${userEnv user}
        exec ${lib.getExe' openrc "rc-service"} --user "$2" "$1"
      ''
    );

  # as the system's status, from the user's state directory
  userStatus =
    tree:
    let
      inherit (tree) user;
    in
    toString (
      hlib.shell.write "openrc-user-status-${tree.id}" (
        ''
          started=/nonexistent
          if [ -e ${userEnv user} ]; then
            . ${userEnv user}
            started=$XDG_RUNTIME_DIR/openrc/started
          fi
        ''
        + lib.concatStrings (
          lib.mapAttrsToList (name: unit: ''
            if [ -e "$started"/${name} ]; then
              printf '%s\t%s\n' ${lib.escapeShellArg name} ${
                if kindOf unit == "oneshot" then "'done'" else "running"
              }
            else
              printf '%s\tstopped\n' ${lib.escapeShellArg name}
            fi
          '') tree.units
        )
      )
    );
in
{
  options.providers.services = {
    backend = lib.mkOption {
      type = lib.types.enum [ "openrc" ];
    };

    # it has a per-user mode: `user.implementations.openrc` below
    user.backend = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum [ "openrc" ]);
    };
  };

  config = lib.mkMerge [
    {
      providers.services.user.implementations.openrc = {
        supervisor.command = tree: [ (userSupervisor tree) ];
        ctl = tree: userCtl tree.user;
        status = userStatus;
      };

      providers.services.units = hlib.backends.userRootUnits "service directory" (
        cfg.user.usersOf "openrc"
      );
    }

    (lib.mkIf (cfg.backend == "openrc") {
      providers.services.features.native = {
        # supervise-daemon cannot bound a unit's start or stop
        startTimeout = false;
        stopTimeout = false;

        # No notify or s6. No pidfile: supervise-daemon would treat the fork as the daemon dying.
        readiness = [
          "fork"
        ];

        # command_user, which supervise-daemon takes as user:group
        user = true;
        group = true;

        path = true;

        cgroups = false;
      };

      # harmonix's probes, through hlib.readiness.scriptFor
      # harmonix's wrapper, through hlib.emulation.cgroupEnter
      providers.services.features.emulated.cgroups = true;

      providers.services.features.emulated.readiness = [
        "waitFor.socket"
        "waitFor.path"
        "waitFor.check"
      ];

      providers.services.pid1.exec = [ "${openrc}/bin/openrc-init" ];

      # Under another init: the runlevels openrc-init would run. `openrc` exits once they are up;
      # supervise-daemon keeps the services running.
      providers.services.pid1.hosted = {
        child = toString (
          hlib.shell.write "openrc-child" ''
            for level in sysinit boot default; do
              ${openrc}/bin/openrc "$level" || echo "openrc: runlevel $level failed" >&2
            done
            exec ${lib.getExe' pkgs.busybox "sleep"} infinity
          ''
        );

        # every service down, then the shutdown units
        stop = "${openrc}/bin/openrc shutdown";
      };

      # Fingerprints seeded at boot, not in activation, which also runs on switch. openrc's own
      # mount scripts are not in the generated runlevels, so harmonix-init mounts these.
      providers.services.initPaths = {
        ${runUnits}.copy = {
          from = initd;
          writable = true;
        };
      }
      // hlib.backends.bareInitPaths;

      # `now`: without a time, openrc-shutdown does nothing.
      providers.services.pid1.shutdownCommands = {
        poweroff = "${openrc}/bin/openrc-shutdown --poweroff now";
        reboot = "${openrc}/bin/openrc-shutdown --reboot now";
        halt = "${openrc}/bin/openrc-shutdown --halt now";
      };

      # PAM stacks for supervise-daemon and start-stop-daemon, from openrc. Without them, units
      # with `user` fail authentication.
      security.pam.services = {
        supervise-daemon.text = ''
          auth      required  pam_permit.so
          account   required  pam_permit.so
          password  required  pam_deny.so
          session   optional  pam_limits.so conf=/etc/security/limits.conf
        '';

        start-stop-daemon.text = ''
          auth      required  pam_permit.so
          account   required  pam_permit.so
          password  required  pam_deny.so
          session   optional  pam_limits.so conf=/etc/security/limits.conf
        '';
      };

      environment.etc."init.d".source = initd;
      environment.etc."runlevels".source = runlevels;

      # Start services in parallel. One at a time, a oneshot that waits could block the unit it
      # waits for (tests/providers/core/readiness).
      environment.etc."rc.conf".text = ''
        rc_parallel="YES"
      '';

      environment.systemPackages = [ openrc ];

      # A unit is running if it is in /run/openrc/started. Units not started report `stopped`.
      providers.services.ctl.status = toString (
        hlib.shell.write "openrc-status" (
          lib.concatStrings (
            lib.mapAttrsToList (name: unit: ''
              if [ -e /run/openrc/started/${name} ]; then
                printf '%s\t%s\n' ${lib.escapeShellArg name} ${
                  if kindOf unit == "oneshot" then "'done'" else "running"
                }
              else
                printf '%s\tstopped\n' ${lib.escapeShellArg name}
              fi
            '') bootSide
          )
        )
      );

      providers.services.switch = {
        # Read /run/openrc/started directly. rc-status skips services whose script is gone, which
        # are the units a switch removes.
        list = hlib.shell.write "openrc-list" ''
          export PATH=${
            lib.makeBinPath [
              pkgs.busybox
            ]
          }:$PATH

          [ -d /run/openrc/started ] || exit 0

          for path in /run/openrc/started/*; do
            unit=$(basename "$path")
            [ "$unit" = '*' ] && continue

            # A unit with no recorded fingerprint is still listed, as `unknown`, so the engine
            # reconciles it.
            fp=unknown
            if [ -e ${runUnits}/"$unit" ]; then
              fp=$(sed -n 's/^# fingerprint: //p' ${runUnits}/"$unit")
            fi

            printf '%s\t%s\n' "$unit" "''${fp:-unknown}"
          done
        '';

        # units started here inherit this PATH, so openrc only
        activate = hlib.shell.write "openrc-activate" ''
          export PATH=${lib.makeBinPath [ openrc ]}:$PATH

          while read -r unit; do
            rc-service "$unit" start || echo "  start $unit failed" >&2

            # record the fingerprint after starting, so a failed start is not recorded
            if [ -e /etc/init.d/"$unit" ]; then
              ${lib.getExe' pkgs.busybox "mkdir"} -p ${runUnits}
              ${lib.getExe' pkgs.busybox "install"} -m 0755 /etc/init.d/"$unit" ${runUnits}/"$unit"
            fi
          done
        '';

        deactivate = hlib.shell.write "openrc-deactivate" ''
          export PATH=${
            lib.makeBinPath [
              openrc
              pkgs.busybox
            ]
          }:$PATH

          while read -r unit; do
            # Point the started-service link at this generation's copy of the script, so stopping
            # works for units this switch removes.
            if [ -L /run/openrc/started/"$unit" ] && [ ! -e /run/openrc/started/"$unit" ] && [ -x ${runUnits}/"$unit" ]; then
              ln -sfn ${runUnits}/"$unit" /run/openrc/started/"$unit"
            fi

            # --nodeps: leave the units that need it running; `requires` only gates starting
            rc-service "$unit" --nodeps stop || echo "  stop $unit failed" >&2

            rm -f ${runUnits}/"$unit"
          done
        '';
      };
    })
  ];
}
