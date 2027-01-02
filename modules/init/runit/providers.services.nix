# A providers.services implementation backed by runit.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.providers.services;

  inherit (import ./tree.nix { inherit pkgs lib hlib; }) mkdir serviceTree;

  # Shutdown units stay out of the scan directory, where they would start at boot. Stage 3 runs
  # them.
  bootSide = hlib.shutdown.bootSideOf cfg.units;

  shutdownScript = hlib.shutdown.scriptFor cfg;

  # `sv` calls name the directory explicitly; SVDIR defaults elsewhere
  # not /run/service, which s6-linux-init's s6-svscan scans
  systemScanDir = "/run/runit/service";
  systemLatchDir = "/run/providers-services";

  # a user's directory, created as root at boot (same as the dinit backend)
  inherit (hlib.backends) userRoot;
  userScanDir = user: "${userRoot user}/service";
  userLatchDir = user: "${userRoot user}/latch";

  serviceDir = serviceTree {
    label = "system";
    units = bootSide;
    latchDir = systemLatchDir;
    fingerprints = cfg.switch.fingerprints;
    logCommands = cfg.log.commands;
    cgroups = { };
  };

  sv = lib.getExe' pkgs.runit "sv";

  # Every service in a scan directory, including ones added by hand, as `name<TAB>state`.
  statusScript =
    label: scanDir:
    toString (
      hlib.shell.write "runit-status-${label}" ''
        for dir in ${scanDir}/*; do
          [ -d "$dir" ] || continue
          unit=$(${lib.getExe' pkgs.busybox "basename"} "$dir")

          case "$(${sv} status "$dir" 2>/dev/null)" in
            run:*) state=running ;;
            finish:*) state=stopping ;;
            down:*) state=stopped ;;
            *) state=unknown ;;
          esac

          printf '%s\t%s\n' "$unit" "$state"
        done
      ''
    );

  # ---- the user scope ----
  #
  # A user's tree runs under its own runsvdir in /run/user-services/<user>.
  userUnits = u: lib.filterAttrs (_: unit: unit.enable) u.units;

  userServiceDir =
    user: u:
    serviceTree {
      label = "user-${user}";
      units = userUnits u;
      latchDir = userLatchDir user;
      logCommands = u.log.commands;
      cgroups = { inherit user; };
    };

  # What a session runs: copy the tree to a writable place, then exec runsvdir.
  #
  # Files are refreshed in place rather than the tree deleted, so a second session for the same
  # user cannot remove the first one's tree. The second runsvdir finds every service locked and
  # does nothing.
  userSupervisor =
    user: u:
    toString (
      hlib.shell.write "runit-user-supervisor-${user}" ''
        set -e
        inherited=''${PATH-}
        export PATH=${
          lib.makeBinPath [
            pkgs.runit
            pkgs.busybox
          ]
        }:$PATH

        ${mkdir} -p ${userLatchDir user} ${userScanDir user}

        # clear the last session's latches, or units would not wait for their dependencies
        rm -f ${userLatchDir user}/*.ready

        # drop services the user no longer has, unless another session's runsv still runs one
        units=" ${lib.concatStringsSep " " (lib.attrNames (userUnits u))} "
        for dir in ${userScanDir user}/*/; do
          [ -d "$dir" ] || continue
          case "$units" in
            *" $(basename "$dir") "*) continue ;;
          esac
          sv status "$dir" >/dev/null 2>&1 || rm -rf "$dir"
        done

        ${lib.concatStringsSep "\n" (
          lib.mapAttrsToList (name: _: ''
            ${mkdir} -p ${userScanDir user}/${name}
            cp -fL ${userServiceDir user u}/${name}/run ${userScanDir user}/${name}/run
            chmod u+w ${userScanDir user}/${name}/run
            ${
              # left down until graphicalOpen
              if lib.elem name u.graphical then
                ": > ${userScanDir user}/${name}/down"
              else
                "rm -f ${userScanDir user}/${name}/down"
            }
            ${
              if (u.log.commands.${name} or null) != null then
                ''
                  ${mkdir} -p ${userScanDir user}/${name}/log
                  cp -fL ${userServiceDir user u}/${name}/log/run ${userScanDir user}/${name}/log/run
                  chmod u+w ${userScanDir user}/${name}/log/run
                ''
              else
                # a logger left by an earlier generation
                "rm -rf ${userScanDir user}/${name}/log"
            }
          '') (userUnits u)
        )}

        # no `-P`: run scripts already use setsid
        # units inherit this PATH: runit only, which runsvdir needs to exec runsv
        export PATH=${lib.makeBinPath [ pkgs.runit ]}''${inherited:+:$inherited}
        exec ${pkgs.runit}/bin/runsvdir ${userScanDir user}
      ''
    );

  graphicalDirs =
    user:
    lib.concatMapStringsSep " " (name: "${userScanDir user}/${name}") cfg.user.trees.${user}.graphical;

  graphicalOpen =
    user:
    hlib.shell.write "runit-graphical-open-${user}" ''
      for dir in ${graphicalDirs user}; do
        # runsvdir starts each runsv a moment after it starts itself
        until ${sv} status "$dir" >/dev/null 2>&1; do ${lib.getExe' pkgs.busybox "sleep"} 0.1; done
        ${sv} up "$dir" || failed=1
      done
      exit "''${failed:-0}"
    '';

  # Clears their latches too, or the next open would not wait for dependencies.
  graphicalClose =
    user:
    hlib.shell.write "runit-graphical-close-${user}" ''
      ${sv} -w 4 force-stop ${graphicalDirs user} >/dev/null
      ${lib.getExe' pkgs.busybox "rm"} -f ${
        lib.concatMapStringsSep " " (
          name: "${userLatchDir user}/${name}.ready"
        ) cfg.user.trees.${user}.graphical
      }
    '';

  # HUP, not TERM: on TERM runsvdir exits and leaves its services running. On HUP it stops each
  # runsv, which stops its service.
  userStopSignal = "HUP";

  # `sv <verb> <unit>` with SVDIR set to the user's tree
  userCtl =
    user:
    toString (
      hlib.shell.write "runit-user-ctl-${user}" ''
        export SVDIR=${userScanDir user}
        exec ${sv} "$@"
      ''
    );

  # what this backend does for one user's tree
  userSupervisorFor = user: {
    command = [ (userSupervisor user cfg.user.trees.${user}) ];
    stopSignal = userStopSignal;
    graphical.open = [ "${graphicalOpen user}" ];
    graphical.close = [ "${graphicalClose user}" ];
    ctl = userCtl user;
    status = statusScript "user-${user}" (userScanDir user);
  };
in
{
  options.providers.services = {
    backend = lib.mkOption {
      type = lib.types.enum [ "runit" ];
    };

    # it has a per-user mode, for the users whose backend it is
    user.backend = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum [ "runit" ]);
    };
    users = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, config, ... }:
          {
            config = lib.mkIf (config.backend == "runit") {
              supervisor = userSupervisorFor name;
            };
          }
        )
      );
    };
  };

  config = lib.mkMerge [
    (lib.mkIf (cfg.backend == "runit") {
      providers.services.features.native = {
        # stopping is TERM then KILL on a fixed schedule
        startTimeout = false;
        stopTimeout = false;

        # No notify or s6. No pidfile: runsv would restart a forking daemon forever.
        readiness = [
          "fork"
        ];

        # via chpst
        user = true;
        group = true;

        # set by the run script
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

      # runsvdir runs under an init, runit-init unless another is chosen
      providers.init.backend = lib.mkOverride 1100 "runit-init";

      providers.services.pid1.hosted = {
        # Copy the services somewhere writable and create the latch directory, then supervise.
        # runit on PATH, since runsvdir execs runsv by name. `-P` gives each runsv a session,
        # which agetty needs for a controlling terminal.
        child = toString (
          hlib.shell.write "runit-child" ''
            inherited=''${PATH-}
            export PATH=${
              lib.makeBinPath [
                pkgs.runit
                pkgs.busybox
              ]
            }:$PATH
            mkdir -p ${systemLatchDir} ${dirOf systemScanDir}
            rm -rf ${systemScanDir}
            cp -rL ${serviceDir} ${systemScanDir}
            chmod -R u+w ${systemScanDir}
            # units inherit this PATH: runit only, which runsvdir needs to exec runsv
            export PATH=${lib.makeBinPath [ pkgs.runit ]}''${inherited:+:$inherited}
            exec runsvdir -P ${systemScanDir}
          ''
        );

        # every service at once, as runit has no order; KILL after 10s. Then the shutdown units.
        stop = toString (
          hlib.shell.write "runit-stop" ''
            ${lib.getExe' pkgs.runit "sv"} -w 10 force-stop ${systemScanDir}/* > /dev/null
            ${lib.optionalString (shutdownScript != null) "${shutdownScript}"}
          ''
        );
      };

      providers.services.ctl.status = statusScript "system" systemScanDir;

      providers.services.switch = {
        list = hlib.shell.write "runit-list" ''
          for dir in ${systemScanDir}/*; do
            [ -d "$dir" ] || continue
            unit=$(${lib.getExe' pkgs.busybox "basename"} "$dir")
            ${sv} status "$dir" 2>/dev/null | ${lib.getExe' pkgs.busybox "grep"} -q '^run:' || continue

            # A service with no fingerprint (e.g. added by hand) is still listed, as `unknown`,
            # so the engine reconciles it.
            if [ -e "$dir/fingerprint" ]; then
              printf '%s\t%s\n' "$unit" "$(cat "$dir/fingerprint")"
            else
              printf '%s\tunknown\n' "$unit"
            fi
          done
        '';

        activate = hlib.shell.write "runit-activate" ''
          export PATH=${lib.makeBinPath [ pkgs.busybox ]}:$PATH

          while read -r unit; do
            # Copy the new definition into the scan directory first. Replace only our files;
            # `supervise/` belongs to the running runsv. Skip units neither tree has.
            if [ ! -d ${serviceDir}/"$unit" ] && [ ! -d ${systemScanDir}/"$unit" ]; then
              continue
            fi

            if [ -d ${serviceDir}/"$unit" ]; then
              new=${serviceDir}/"$unit"
              dir=${systemScanDir}/"$unit"
              mkdir -p "$dir"

              # runsv reads log/ only when it starts, so a changed logger needs a new runsv. The
              # unit is stopped by now, so `exit` ends it at once.
              if [ "$(cat "$new/log/run" 2>/dev/null)" != "$(cat "$dir/log/run" 2>/dev/null)" ]; then
                rm -rf "$dir/log"
                if [ -e "$new/log/run" ]; then
                  mkdir -p "$dir/log"
                  cp -fL "$new/log/run" "$dir/log/run"
                  chmod u+w "$dir/log/run"
                fi
                ${sv} exit "$dir" >/dev/null 2>&1 || :
                for _ in $(seq 1 100); do
                  ${sv} status "$dir" >/dev/null 2>&1 || break
                  sleep 0.1
                done
              fi

              cp -fL "$new/run" "$dir/run"
              cp -fL "$new/fingerprint" "$dir/fingerprint"
              chmod u+w "$dir/run" "$dir/fingerprint"

              # runsvdir rescans every 5s; wait for a runsv before `sv start`
              for _ in $(seq 1 100); do
                ${sv} status "$dir" >/dev/null 2>&1 && break
                sleep 0.1
              done
            fi

            ${sv} start ${systemScanDir}/"$unit" || echo "start $unit failed" >&2
          done
        '';

        deactivate = hlib.shell.write "runit-deactivate" ''
          while read -r unit; do
            ${sv} stop ${systemScanDir}/"$unit" || echo "stop $unit failed" >&2
            rm -f ${systemLatchDir}/"$unit".ready
          done
        '';
      };
    })
  ];
}
