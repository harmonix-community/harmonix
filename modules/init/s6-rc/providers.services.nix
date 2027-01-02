# A providers.services implementation backed by s6-rc.
#
# Units are compiled into an s6-rc database at build time. s6 readiness is native, through
# `notification-fd`; pid files are not supported.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.providers.services;

  s6rc = hlib.packages.s6.s6-rc;

  # a user's units run in their session's cgroup
  userLib =
    user:
    import ./tree.nix {
      inherit pkgs lib hlib;
      cgroups = { inherit user; };
      inherit (cfg.user.trees.${user}) graphical;
    };

  # the system's units switch user and group through setpriv, when that emulation is on, and go
  # in their own cgroups
  systemDatabaseFor =
    (import ./tree.nix {
      inherit pkgs lib hlib;
      switchUser = if cfg.emulate.group then hlib.emulation.group else null;
      cgroups = { };
    }).databaseFor;

  # Shutdown units are left out of the database, which is started whole at boot. rc.shutdown
  # runs them.
  bootSide = hlib.shutdown.bootSideOf cfg.units;

  shutdownScript = hlib.shutdown.scriptFor cfg;

  # Reads unit names on stdin and keeps those in this database, in $units. s6-rc rejects a
  # whole change that names an unknown service.
  knownFilter = ''
    known=" ${lib.concatStringsSep " " (lib.attrNames bootSide)} "
    units=""
    while read -r unit; do
      case "$known" in
        *" $unit "*) units="$units $unit" ;;
      esac
    done
  '';

  database = systemDatabaseFor "system" bootSide cfg.log.commands;

  live = "/run/s6-rc";

  # Under s6-linux-init, s6-rc joins PID 1's supervision tree as on any s6 system. Under another
  # init it runs its own s6-svscan.
  attached = config.providers.init.backend == "s6-linux-init";
  scanDir = if attached then "/run/service" else "/run/s6-rc-service";

  # ---- the user scope ----
  #
  # A user's tree runs under its own s6-svscan and s6-rc, in /run/user-services/<user>.
  inherit (hlib.backends) userRoot;
  userLive = user: "${userRoot user}/live";
  userScanDir = user: "${userRoot user}/service";

  userUnits = u: lib.filterAttrs (_: unit: unit.enable) u.units;
  userDatabase = user: u: (userLib user).databaseFor "user-${user}" (userUnits u) u.log.commands;

  # s6-svscan's SIGTERM handler. Stops the services through s6-rc first, so they stop in
  # dependency order, and removes the live directory for the next session.
  userSigterm =
    user:
    hlib.shell.write "s6-rc-user-sigterm-${user}" ''
      ${lib.getExe' s6rc "s6-rc"} -l ${userLive user} -bDa change || :
      ${lib.getExe' pkgs.busybox "rm"} -rf ${userLive user}
      exec ${lib.getExe' hlib.packages.s6.s6 "s6-svscanctl"} -t ${userScanDir user}
    '';

  # What a session runs. It execs into s6-svscan, so the launcher signals s6-svscan directly.
  #
  # The database is copied out of the store first: s6-rc-init writes into the service
  # directories it copies, and as a non-root user it cannot write to read-only ones.
  #
  # s6-rc-init needs a running s6-svscan, so it runs in the background until the scanner
  # reports readiness through a fifo.
  userSupervisor =
    user: u:
    toString (
      hlib.shell.write "s6-rc-user-supervisor-${user}" ''
        set -e
        inherited=''${PATH-}
        export PATH=${
          lib.makeBinPath [
            hlib.packages.s6.s6
            s6rc
            pkgs.busybox
          ]
        }:$PATH

        # A second session for the same user is refused, leaving the first one's tree intact.
        # A lock, not s6-svscan's control fifo, which outlives it.
        mkdir -p ${userRoot user}
        exec 9>${userRoot user}/lock
        if ! ${lib.getExe' pkgs.busybox "flock"} -n 9; then
          echo "s6-rc: a supervision tree for ${user} is already running" >&2
          exit 1
        fi

        # Start clean: s6-rc-init refuses an existing live directory, and a leftover scan
        # directory would start every unit at once. chmod first, as leftovers may be read-only.
        chmod -R u+w ${userRoot user}/db ${userLive user} ${userScanDir user} 2>/dev/null || :
        rm -rf ${userRoot user}/db ${userLive user} ${userScanDir user}

        cp -rL ${userDatabase user u}/db ${userRoot user}/db
        chmod -R u+rwX ${userRoot user}/db

        mkdir -p ${userScanDir user}/.s6-svscan
        ln -sf ${userSigterm user} ${userScanDir user}/.s6-svscan/SIGTERM

        ready=${userRoot user}/s6-svscan.ready
        rm -f "$ready"
        mkfifo "$ready"
        (
          read -r _ < "$ready"
          rm -f "$ready"
          s6-rc-init -c ${userRoot user}/db -l ${userLive user} ${userScanDir user}
          # no `-p`, which would stop graphical units already started
          s6-rc -l ${userLive user} -b -u change everything
        ) &

        # units inherit this PATH: s6 and s6-rc only, which the scanner and oneshot runner exec
        export PATH=${supervisorPath}''${inherited:+:$inherited}
        exec s6-svscan -d 3 ${userScanDir user} 3>"$ready"
      ''
    );

  graphicalOpen =
    user:
    hlib.shell.write "s6-rc-graphical-open-${user}" ''
      until ${lib.getExe' s6rc "s6-rc"} -l ${userLive user} -a list >/dev/null 2>&1; do
        ${lib.getExe' pkgs.busybox "sleep"} 0.1
      done
      # -b: the login units may still be starting
      exec ${lib.getExe' s6rc "s6-rc"} -l ${userLive user} -b -u change ${(userLib user).graphicalBundle}
    '';

  graphicalClose =
    user:
    hlib.shell.write "s6-rc-graphical-close-${user}" ''
      exec ${lib.getExe' s6rc "s6-rc"} -l ${userLive user} -b -d change ${(userLib user).graphicalBundle}
    '';

  # `<verb> <unit>`, translated to s6-rc's `-u`/`-d change`
  userCtl =
    user:
    toString (
      hlib.shell.write "s6-rc-user-ctl-${user}" ''
        verb="$1"
        shift

        s6rc() { exec ${lib.getExe' s6rc "s6-rc"} -l ${userLive user} "$@"; }

        case "$verb" in
          start) s6rc -u change "$@" ;;
          stop) s6rc -d change "$@" ;;
          restart)
            ${lib.getExe' s6rc "s6-rc"} -l ${userLive user} -d change "$@"
            s6rc -u change "$@"
            ;;
          status) exec ${lib.getExe' hlib.packages.s6.s6 "s6-svstat"} ${userScanDir user}/"$1" ;;
          *)
            echo "s6-rc: unknown verb $verb" >&2
            exit 2
            ;;
        esac
      ''
    );

  # a unit is running if it is in the up set
  userStatus =
    user: u:
    toString (
      hlib.shell.write "s6-rc-user-status-${user}" ''
        up=$(${lib.getExe' s6rc "s6-rc"} -l ${userLive user} -a list 2>/dev/null || :)

        for unit in ${lib.concatStringsSep " " (lib.attrNames (userUnits u))}; do
          if printf '%s\n' "$up" | ${lib.getExe' pkgs.busybox "grep"} -qx -- "$unit"; then
            state=running
          else
            state=stopped
          fi

          printf '%s\t%s\n' "$unit" "$state"
        done
      ''
    );
  # The running generation's fingerprints, seeded at boot. Not in /etc, which a switch rewrites
  # before the engine reads it.
  runFingerprints = "/run/s6-rc-fingerprints";

  fingerprintDir = hlib.backends.fingerprintDir {
    name = "s6-rc-fingerprints";
    inherit (cfg.switch) fingerprints;
  };

  # ---- under PID 1 ----

  # what units inherit from the scanner
  supervisorPath = lib.makeBinPath [
    hlib.packages.s6.s6
    s6rc
  ];

  path = lib.makeBinPath [
    hlib.packages.s6.s6
    s6rc
    pkgs.busybox
  ];

  # Under another init: s6-rc's own s6-svscan, as PID 1's child. Start clean: s6-rc-init refuses
  # an existing live directory. It needs a running s6-svscan, so it runs in the background until
  # the scanner reports readiness through a fifo.
  child = hlib.shell.write "s6-rc-child" ''
    set -e
    inherited=''${PATH-}
    export PATH=${path}:$PATH

    rm -rf ${live} ${scanDir}
    mkdir -p ${scanDir}

    ready=/run/s6-rc-svscan.ready
    rm -f "$ready"
    mkfifo "$ready"
    (
      read -r _ < "$ready"
      rm -f "$ready"
      s6-rc-init -c ${database}/db -l ${live} ${scanDir}
      exec s6-rc -l ${live} -v2 -up change everything
    ) &

    # units inherit this PATH: s6 and s6-rc only, which the scanner and oneshot runner exec
    export PATH=${supervisorPath}''${inherited:+:$inherited}
    exec s6-svscan -d 3 ${scanDir} 3>"$ready"
  '';

  # Under s6-linux-init: its rc.init, run once PID 1's s6-svscan is up.
  attach = hlib.shell.write "s6-rc-attach" ''
    set -e
    export PATH=${path}:$PATH

    s6-rc-init -c ${database}/db -l ${live} ${scanDir}
    exec s6-rc -l ${live} -v2 -up change everything
  '';

  # Every unit down in dependency order, then the shutdown units. Its own s6-svscan then exits;
  # PID 1's is s6-linux-init's to stop.
  stop = hlib.shell.write "s6-rc-stop" ''
    ${lib.getExe' s6rc "s6-rc"} -l ${live} -v2 -bDa change || :
    ${lib.optionalString (shutdownScript != null) shutdownScript}
    ${lib.optionalString (
      !attached
    ) "${lib.getExe' hlib.packages.s6.s6 "s6-svscanctl"} -t ${scanDir} || :"}
  '';
in
{
  options.providers.services = {
    backend = lib.mkOption {
      type = lib.types.enum [ "s6-rc" ];
    };

    # it has a per-user mode: `user.implementations.s6-rc` below
    user.backend = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum [ "s6-rc" ]);
    };
  };

  config = lib.mkMerge [
    {
      # stopped by the default TERM; see userSigterm
      providers.services.user.implementations.s6-rc = {
        supervisor.command = user: [ (userSupervisor user cfg.user.trees.${user}) ];
        graphical.open = user: [ "${graphicalOpen user}" ];
        graphical.close = user: [ "${graphicalClose user}" ];
        ctl = userCtl;
        status = user: userStatus user cfg.user.trees.${user};
      };

      providers.services.units = hlib.backends.userRootUnits "supervision directory" (
        cfg.user.usersOf "s6-rc"
      );
    }

    (lib.mkIf (cfg.backend == "s6-rc") {
      providers.services.features.native = {
        # `timeout-up` and `timeout-down`, per unit
        startTimeout = true;
        stopTimeout = true;

        # No notify. No pidfile: s6-supervise would restart a forking daemon forever.
        readiness = [
          "fork"
          "s6"
        ];

        user = true;
        group = false;
        path = true;

        cgroups = false;
      };

      # harmonix's probes, through hlib.readiness.scriptFor
      # setpriv, through hlib.emulation.group
      providers.services.features.emulated.group = true;

      # harmonix's wrapper, through hlib.emulation.cgroupEnter
      providers.services.features.emulated.cgroups = true;

      providers.services.features.emulated.readiness = [
        "waitFor.socket"
        "waitFor.path"
        "waitFor.check"
      ];

      # a unit is running if it is in the up set
      providers.services.ctl.status = toString (
        hlib.shell.write "s6-rc-status" ''
          up=$(${lib.getExe' s6rc "s6-rc"} -l ${live} -a list 2>/dev/null || :)

          for unit in ${lib.concatStringsSep " " (lib.attrNames bootSide)}; do
            if printf '%s\n' "$up" | ${lib.getExe' pkgs.busybox "grep"} -qx -- "$unit"; then
              state=running
            else
              state=stopped
            fi

            printf '%s\t%s\n' "$unit" "$state"
          done
        ''
      );

      providers.services.switch = {
        list = hlib.shell.write "s6-rc-list" ''
          # A unit with no recorded fingerprint is still listed, as `unknown`, so the engine
          # reconciles it.
          known=" ${lib.concatStringsSep " " (lib.attrNames bootSide)} "

          # not running, as when switching in from another backend: nothing of it runs
          [ -d ${live} ] || exit 0

          # a failed query must fail the switch, not read as "nothing runs"
          listed=$(${lib.getExe' s6rc "s6-rc"} -l ${live} -a list) || {
            echo "s6-rc-list: s6-rc list failed" >&2
            exit 1
          }
          printf '%s\n' "$listed" | while read -r unit; do
            # skip s6-rc internals such as s6rc-oneshot-runner, or the engine would stop them
            case "$known" in
              *" $unit "*) ;;
              *) continue ;;
            esac

            fp="${runFingerprints}/$unit"
            if [ -e "$fp" ]; then
              printf '%s\t%s\n' "$unit" "$(cat "$fp")"
            else
              printf '%s\tunknown\n' "$unit"
            fi
          done
        '';

        activate = hlib.shell.write "s6-rc-activate" ''
          export PATH=${lib.makeBinPath [ pkgs.busybox ]}:$PATH

          ${knownFilter}
          [ -n "$units" ] || exit 0

          # Switch the live state to the new database, so new units can start. Here and not in
          # deactivate, which needs the old database to stop removed units.
          ${lib.getExe' s6rc "s6-rc-update"} -v2 -t 30000 -l ${live} ${database}/db

          ${lib.getExe' s6rc "s6-rc"} -v2 -t 30000 -l ${live} -u change $units

          # bring back the dependants s6-rc took down with the units it stopped, once s6-svscan has
          # started supervisors for the updated service directories
          ${lib.getExe' hlib.packages.s6.s6 "s6-svscanctl"} -a ${scanDir}
          for d in ${live}/servicedirs/*; do
            for _ in $(seq 50); do ${lib.getExe' hlib.packages.s6.s6 "s6-svok"} "$d" && break; sleep 0.1; done
          done
          ${lib.getExe' s6rc "s6-rc"} -v2 -t 30000 -l ${live} -u change everything

          # record fingerprints after the change, so failed units are not recorded
          mkdir -p ${runFingerprints}
          for unit in $units; do
            if [ -e ${fingerprintDir}/"$unit" ]; then
              cp -f ${fingerprintDir}/"$unit" ${runFingerprints}/"$unit"
            fi
          done
        '';

        deactivate = hlib.shell.write "s6-rc-deactivate" ''
          export PATH=${lib.makeBinPath [ pkgs.busybox ]}:$PATH

          ${knownFilter}
          [ -n "$units" ] || exit 0

          ${lib.getExe' s6rc "s6-rc"} -v2 -t 30000 -l ${live} -d change $units

          for unit in $units; do
            rm -f ${runFingerprints}/"$unit"
          done
        '';
      };

      # s6-svscan runs under an init, s6-linux-init unless another is chosen
      providers.init.backend = lib.mkOverride 1100 "s6-linux-init";

      providers.services.pid1.hosted = {
        child = toString child;
        stop = toString stop;
      };

      init.s6-linux-init = lib.mkIf attached {
        rcInit = toString attach;
        rcShutdown = toString stop;
      };

      # seeded at boot, not in activation, which also runs on switch
      providers.services.initPaths.${runFingerprints}.copy = {
        from = fingerprintDir;
        writable = true;
      };
    })
  ];
}
