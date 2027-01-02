{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.providers.services;

  # the users whose trees dinit supervises
  dinitUsers = cfg.user.usersOf "dinit";

  dinitLib = import ./tree.nix { inherit pkgs lib hlib; };
  inherit (dinitLib) settingsFormat unitFile;

  # The running generation's fingerprints, seeded at boot. Not in /etc, which a switch rewrites
  # before the engine reads it.
  runFingerprints = "/run/dinit-fingerprints";

  fingerprintDir = hlib.backends.fingerprintDir {
    name = "dinit-fingerprints";
    inherit (cfg.switch) fingerprints;
  };

  # Shutdown units as one ordered script, run as the latch's stop-command. dinit does not
  # reliably order separate stop-commands.
  shutdownScript = hlib.shutdown.scriptFor cfg;

  enabled = hlib.shutdown.bootSideOf cfg.units;

  # The latch does nothing at boot and stops last, running the shutdown script. Every unit that
  # requires nothing depends on it, so everything else stops first.
  latchName = "providers-services-shutdown";

  latch = {
    type = "scripted";
    command = true';

    # Kill leftover processes before the shutdown script runs. Only as PID 1: under another init
    # it would also kill that init's shutdown script, which then kills what is left itself.
    options = lib.optional (config.providers.init.backend == "self") "kill-all-on-stop";
  }
  // lib.optionalAttrs (shutdownScript != null) {
    stop-command = "${shutdownScript}";
  };

  true' = lib.getExe' pkgs.busybox "true";

  # ---- the user role ----
  #
  # Each user's manager starts their own dinit instance, with any PID 1.
  userDir = user: "dinit-user/${user}";
  socketDir = user: "/run/user-services/${user}";

  # Each unit's state via `dinitctl status`, not list's undocumented glyphs. `sockArgs` picks
  # the system or a user's instance.
  statusScript =
    name: sockArgs:
    toString (
      hlib.shell.write name ''
        ${lib.getExe' config.init.dinit.package "dinitctl"} ${sockArgs} list 2>/dev/null |
          ${lib.getExe' pkgs.busybox "sed"} -n 's/.*][[:space:]]*//; s/[[:space:]].*//; /./p' |
          while read -r unit; do
            case "$unit" in boot|default|${latchName}|${graphicalName}) continue ;; esac
            state=$(
              ${lib.getExe' config.init.dinit.package "dinitctl"} ${sockArgs} status "$unit" 2>/dev/null |
                ${lib.getExe' pkgs.busybox "sed"} -n 's/^[[:space:]]*State:[[:space:]]*//p'
            )
            case "$state" in
              STARTED) state=running ;;
              STOPPED) state=stopped ;;
              STARTING) state=starting ;;
              STOPPING) state=stopping ;;
              *) state=unknown ;;
            esac
            printf '%s\t%s\n' "$unit" "$state"
          done
      ''
    );

  # The lock on a user's graphical units: a root like `boot`, which nothing starts at login.
  graphicalName = "providers-services-graphical";

  graphicalOpen =
    user:
    hlib.shell.write "dinit-graphical-open-${user}" ''
      ctl() { ${lib.getExe' config.init.dinit.package "dinitctl"} -p ${socketDir user}/dinitctl "$@"; }
      until ctl list >/dev/null 2>&1; do ${lib.getExe' pkgs.busybox "sleep"} 0.1; done
      ctl start ${graphicalName}
    '';

  # Stopping the root stops what it alone holds up. The rest is what was started by hand.
  graphicalClose =
    user:
    hlib.shell.write "dinit-graphical-close-${user}" ''
      ctl() { ${lib.getExe' config.init.dinit.package "dinitctl"} -p ${socketDir user}/dinitctl "$@"; }
      ctl stop --ignore-unstarted ${graphicalName}
      for unit in ${lib.concatStringsSep " " cfg.user.trees.${user}.graphical}; do
        ctl stop --ignore-unstarted "$unit" >/dev/null 2>&1
      done
      exit 0
    '';

  # A user's unit files, plus a `boot` root that only waits-for the login units, so one failing
  # unit does not fail the session.
  userFiles =
    user: u:
    lib.mapAttrs'
      (
        name: service:
        lib.nameValuePair "${userDir user}/${name}" {
          source = unitFile "${user}-${name}.env" name service;
        }
      )
      (
        dinitLib.servicesFor {
          inherit (u) units;
          logCommands = u.log.commands;
          cgroups = { inherit user; };

          # Keep output in memory (dinit's default discards it). Read with `dinitctl catlog
          # <unit>`. Lasts as long as the session.
          unlogged = {
            log-type = "buffer";
            # the default 4k wraps too soon
            log-buffer-size = 65536;
          };
        }
      )
    // {
      "${userDir user}/boot".source = dinitLib.bootFor (builtins.removeAttrs u.units u.graphical);
    }
    // lib.optionalAttrs (u.graphical != [ ]) {
      "${userDir user}/${graphicalName}".source = dinitLib.bootFor (lib.getAttrs u.graphical u.units);
    };

  # every file in /etc/dinit.d, but `boot` and `default`
  systemUnits =
    dinitLib.servicesFor {
      units = enabled;
      logCommands = cfg.log.commands;
      switchUser = if cfg.emulate.group then hlib.emulation.group else null;
      cgroups = { };

      # units that require nothing depend on the latch
      extra = _: unit: lib.optionalAttrs (unit.requires == [ ]) { depends-on = [ latchName ]; };
    }
    // {
      ${latchName} = latch;
    };

  # what this backend does for one user's tree
  userSupervisorFor = user: {
    ctl = "${lib.getExe' config.init.dinit.package "dinitctl"} -p ${socketDir user}/dinitctl";
    graphical.open = [ "${graphicalOpen user}" ];
    graphical.close = [ "${graphicalClose user}" ];
    status = statusScript "dinit-status-${user}" "-p ${socketDir user}/dinitctl";
    command = [
      "${config.init.dinit.package}/bin/dinit"
      "--user"
      "-d"
      "/etc/${userDir user}"
      "-p"
      "${socketDir user}/dinitctl"
      "boot"
    ];
  };
in
{
  options.providers.services = {
    backend = lib.mkOption {
      type = lib.types.enum [ "dinit" ];
    };

    # it has a per-user mode, for the users whose backend it is
    user.backend = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum [ "dinit" ]);
    };
    users = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, config, ... }:
          {
            config = lib.mkIf (config.backend == "dinit") {
              supervisor = userSupervisorFor name;
            };
          }
        )
      );
    };
  };

  config = lib.mkMerge [
    (lib.mkIf (cfg.backend == "dinit") {
      providers.services.features.native = {
        startTimeout = true;
        stopTimeout = true;

        # dinit's `readiness-notification` is not used yet, so no notify or s6
        readiness = [
          "fork"
          "waitFor.pidfile"
        ];

        user = true;

        # `run-as` takes a user only
        group = false;
        # via withPath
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

      # /etc/dinit.d, not a store path, so a switch can change the services without restarting
      # PID 1. harmonix-init runs activation, which creates it, first.
      providers.services.pid1.exec = [
        "${config.init.dinit.package}/bin/dinit"
        "-p"
        "/run/dinitctl"
        "-d"
        "/etc/dinit.d"
        "boot"
      ];

      # Under another init: the system's service manager (`-s`) without its PID 1 duties (`-o`),
      # so on shutdown it stops every service and exits.
      providers.services.pid1.hosted =
        let
          pidFile = "/run/dinit.pid";
        in
        {
          child = toString (
            hlib.shell.write "dinit-child" ''
              echo $$ > ${pidFile}
              exec ${config.init.dinit.package}/bin/dinit -s -o -p /run/dinitctl -d /etc/dinit.d -t boot
            ''
          );

          # dinitctl may return before dinit exits; wait up to a minute for it
          stop = toString (
            hlib.shell.write "dinit-stop" ''
              ${lib.getExe' config.init.dinit.package "dinitctl"} -p /run/dinitctl shutdown || :
              pid=$(${lib.getExe' pkgs.busybox "cat"} ${pidFile})
              for _ in $(${lib.getExe' pkgs.busybox "seq"} 600); do
                kill -0 "$pid" 2>/dev/null || break
                ${lib.getExe' pkgs.busybox "sleep"} 0.1
              done
            ''
          );
        };

      # Fingerprints seeded at boot, not in activation, which also runs on switch. dinit mounts
      # nothing itself.
      providers.services.initPaths = {
        ${runFingerprints}.copy = {
          from = fingerprintDir;
          writable = true;
        };
      }
      // hlib.backends.bareInitPaths;

      providers.services.ctl.status = statusScript "dinit-status" "";

      providers.services.pid1.shutdownCommands = {
        poweroff = "${config.init.dinit.package}/bin/poweroff";
        reboot = "${config.init.dinit.package}/bin/reboot";
        halt = "${config.init.dinit.package}/bin/halt";
      };

      environment.systemPackages = [ config.init.dinit.package ];

      environment.etc =
        lib.mapAttrs' (
          name: unit: lib.nameValuePair "dinit.d/${name}" { source = unitFile "${name}.env" name unit; }
        ) systemUnits
        // {
          # `boot` is what dinit starts; it waits for `default`, the root of every unit
          "dinit.d/boot".source = settingsFormat.generate "boot" {
            type = "internal";
            "depends-on.d" = "boot.d";
            "waits-for" = [ "default" ];
          };
          "dinit.d/boot.d/.keep".text = "";
          "dinit.d/default".source = settingsFormat.generate "default" {
            type = "internal";
            "waits-for.d" = "default.d";
          };
          "dinit.d/default.d/.keep".text = "";
        };

      # Links are rebuilt on activation. A switch adds and removes them as it starts and stops
      # units; boot.d only ever has the switch's.
      system.activation.scripts.dinitBootD = {
        deps = [ "etc" ];
        text = ''
          find /etc/dinit.d/boot.d -maxdepth 1 -type l -exec rm -f {} +
        '';
      };
      system.activation.scripts.dinitDefaultD = {
        deps = [ "etc" ];
        text = ''
          default_d="/etc/dinit.d/default.d"
          find "$default_d" -maxdepth 1 -type l -exec rm -f {} +
        ''
        + lib.concatMapStrings (name: "ln -sf ../${name} $default_d/${name}\n") (
          lib.attrNames (lib.filterAttrs (_: u: u.default or false) systemUnits)
        );
      };

      providers.services.switch = {
        # `dinitctl list` includes stopped services, so each unit's state is checked
        list = hlib.shell.write "dinit-list" ''
          # not running, as when switching in from another backend: nothing of it runs
          [ -S /run/dinitctl ] || exit 0

          # a failed query must fail the switch, not read as "nothing runs"
          listed=$(${lib.getExe' config.init.dinit.package "dinitctl"} list) || {
            echo "dinit-list: dinitctl list failed" >&2
            exit 1
          }
          printf '%s\n' "$listed" |
          ${lib.getExe' pkgs.busybox "sed"} -n 's/.*][[:space:]]*//; s/[[:space:]].*//; /./p' |
            while read -r unit; do
              # skip this backend's internal services, and each unit's logger (`<unit>-log`) and
              # readiness companion (`<unit>-ready`)
              case "$unit" in boot|default|${latchName}|${graphicalName}) continue ;; esac
              case "$unit" in
                *-log) ${lib.getExe' config.init.dinit.package "dinitctl"} status "''${unit%-log}" >/dev/null 2>&1 && continue ;;
                *-ready) ${lib.getExe' config.init.dinit.package "dinitctl"} status "''${unit%-ready}" >/dev/null 2>&1 && continue ;;
              esac

              ${lib.getExe' config.init.dinit.package "dinitctl"} status "$unit" 2>/dev/null |
                ${lib.getExe' pkgs.busybox "grep"} -q 'State: STARTED' || continue

              # A unit with no recorded fingerprint is still listed, as `unknown`, so the engine
              # reconciles it.
              fp="${runFingerprints}/$unit"
              if [ -e "$fp" ]; then
                printf '%s\t%s\n' "$unit" "$(cat "$fp")"
              else
                printf '%s\tunknown\n' "$unit"
              fi
            done
        '';

        activate = hlib.shell.write "dinit-activate" ''
          export PATH=${lib.makeBinPath [ pkgs.busybox ]}:$PATH

          while read -r unit; do
            # pick up a changed definition before starting; harmless when it is unchanged
            ${lib.getExe' config.init.dinit.package "dinitctl"} reload "$unit" >/dev/null 2>&1 || true

            # its logger first, so the unit's output has somewhere to go
            if [ -e /etc/dinit.d/"$unit"-log ]; then
              ${lib.getExe' config.init.dinit.package "dinitctl"} reload "$unit"-log >/dev/null 2>&1 || true
              ${lib.getExe' config.init.dinit.package "dinitctl"} start "$unit"-log || echo "start $unit-log failed" >&2
            fi

            ${lib.getExe' config.init.dinit.package "dinitctl"} start "$unit" || echo "start $unit failed" >&2

            # and its readiness companion, which dependants wait on
            if [ -e /etc/dinit.d/"$unit"-ready ]; then
              ${lib.getExe' config.init.dinit.package "dinitctl"} reload "$unit"-ready >/dev/null 2>&1 || true
              ${lib.getExe' config.init.dinit.package "dinitctl"} start "$unit"-ready || echo "start $unit-ready failed" >&2
            fi

            # record the fingerprint after starting, so a failed start is not recorded
            if [ -e ${fingerprintDir}/"$unit" ]; then
              mkdir -p ${runFingerprints}
              cp -f ${fingerprintDir}/"$unit" ${runFingerprints}/"$unit"
            fi
          done
        '';

        deactivate = hlib.shell.write "dinit-deactivate" ''
          while read -r unit; do
            # a unit reachable from the root cannot simply be stopped, so detach it first
            ${lib.getExe' config.init.dinit.package "dinitctl"} rm-dep need boot "$unit" >/dev/null 2>&1 || true
            ${lib.getExe' config.init.dinit.package "dinitctl"} rm-dep waits-for default "$unit" >/dev/null 2>&1 || true
            ${lib.getExe' config.init.dinit.package "dinitctl"} stop "$unit" || echo "stop $unit failed" >&2

            # Its readiness companion and logger next, while the unit is still loaded: dinit
            # must not unload a unit another loaded service names.
            if ${lib.getExe' config.init.dinit.package "dinitctl"} status "$unit"-ready >/dev/null 2>&1; then
              ${lib.getExe' config.init.dinit.package "dinitctl"} rm-dep waits-for default "$unit"-ready >/dev/null 2>&1 || true
              ${lib.getExe' config.init.dinit.package "dinitctl"} stop "$unit"-ready || echo "stop $unit-ready failed" >&2
              ${lib.getExe' config.init.dinit.package "dinitctl"} unload "$unit"-ready >/dev/null 2>&1 || true
              rm -f "/etc/dinit.d/default.d/$unit-ready"
            fi

            if ${lib.getExe' config.init.dinit.package "dinitctl"} status "$unit"-log >/dev/null 2>&1; then
              ${lib.getExe' config.init.dinit.package "dinitctl"} rm-dep waits-for "$unit" "$unit"-log >/dev/null 2>&1 || true
              ${lib.getExe' config.init.dinit.package "dinitctl"} rm-dep waits-for default "$unit"-log >/dev/null 2>&1 || true
              ${lib.getExe' config.init.dinit.package "dinitctl"} stop "$unit"-log || echo "stop $unit-log failed" >&2
              ${lib.getExe' config.init.dinit.package "dinitctl"} unload "$unit"-log >/dev/null 2>&1 || true
              rm -f "/etc/dinit.d/default.d/$unit-log"
            fi

            ${lib.getExe' config.init.dinit.package "dinitctl"} unload "$unit" >/dev/null 2>&1 || true
            rm -f "/etc/dinit.d/boot.d/$unit" "/etc/dinit.d/default.d/$unit"

            rm -f ${runFingerprints}/"$unit"
          done
        '';
      };
    })

    # dinit supervising users' trees, with any PID 1 (including dinit)
    {

      environment.etc = lib.concatMapAttrs userFiles dinitUsers;

      # `-d` above gives each user their own directory; dinit's default search path is shared,
      # and also includes the home directory.
    }
  ];
}
