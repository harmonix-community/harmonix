# A providers.services implementation backed by systemd.
#
# systemd only supervises `providers.services` units here. harmonix's own device manager, login
# manager, logger and tmpfiles stay in place.
#
# So only a curated set of systemd's units is linked, and none of its `*.target.wants`
# directories, which would start journald, udevd and the rest. Based on nixos's
# `upstreamSystemUnits` (nixos/modules/system/boot/systemd.nix).
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.providers.services;
  scfg = config.init.systemd;

  # the users whose trees systemd supervises
  systemdUsers = cfg.user.usersOf "systemd";

  inherit
    (import ./tree.nix {
      inherit pkgs lib hlib;
      inherit (scfg) standardOutput;
    })
    prefix
    unitOf
    rootTarget
    latchService
    renderUnit
    sliceFor
    ;

  # A user's manager cannot open root's outputs, such as /dev/kmsg, so its units inherit the
  # manager's own, which pid 1 opened.
  renderUserUnit =
    tree:
    (import ./tree.nix {
      inherit pkgs lib hlib;
      standardOutput = "inherit";
      userTree = true;
      partOf = if tree.scope == "graphical" then graphicalTarget else null;
    }).renderUnit
      tree.units
      tree.log.commands;

  bootSide = hlib.shutdown.bootSideOf cfg.units;

  # the same shutdown script every backend uses; see providers/services/shutdown.nix
  shutdownScript = hlib.shutdown.scriptFor cfg;

  # Units that require nothing. The latch starts before them, so it stops after everything.
  roots = lib.mapAttrsToList unitOf (lib.filterAttrs (_: u: u.requires == [ ]) bootSide);

  # Runs the shutdown script as its `ExecStop=`. `DefaultDependencies=no` so it stops after the
  # other units, not before.
  latchText = ''
    [Unit]
    Description=harmonix shutdown sequence
    DefaultDependencies=no
    Conflicts=shutdown.target
    Before=shutdown.target ${lib.concatStringsSep " " roots}

    [Service]
    Type=oneshot
    RemainAfterExit=yes
    ExecStart=${lib.getExe' pkgs.busybox "true"}
    ExecStop=${shutdownScript}
  '';

  # The root target wants every unit, since systemd never starts a unit nothing pulls in.
  # `Wants=`, so one failing unit does not fail the boot.
  rootText = ''
    [Unit]
    Description=harmonix default target
  '';

  # ---- the unit tree ----

  # systemd's own units we link. Excluded: everything harmonix provides itself (udev, logind,
  # journald, tmpfiles, dbus, sysctl, modules-load, remount-fs) and the sleep units, which would
  # compete with elogind.
  upstreamUnits = [
    # special targets systemd refers to by name; empty here
    "basic.target"
    "sysinit.target"
    "sockets.target"
    "paths.target"
    "timers.target"
    "slices.target"
    "user.slice"
    "local-fs.target"
    "local-fs-pre.target"
    "remote-fs.target"
    "swap.target"
    "multi-user.target"
    "graphical.target"
    "getty.target"
    "getty-pre.target"
    "network.target"
    "network-pre.target"
    "network-online.target"
    "nss-lookup.target"
    "nss-user-lookup.target"
    "time-set.target"
    "time-sync.target"
    "sound.target"
    "bluetooth.target"
    "printer.target"
    "smartcard.target"

    # shutdown. All are needed, or `systemctl poweroff` fails to enqueue.
    "shutdown.target"
    "umount.target"
    "final.target"
    "exit.target"
    "systemd-exit.service"
    "reboot.target"
    "systemd-reboot.service"
    "poweroff.target"
    "systemd-poweroff.service"
    "halt.target"
    "systemd-halt.service"
    "kexec.target"
    "systemd-kexec.service"

    # a console shell when boot fails
    "emergency.target"
    "emergency.service"
    "rescue.target"
    "rescue.service"
  ];

  ourUnits =
    lib.mapAttrs' (
      name: unit:
      lib.nameValuePair (unitOf name unit) (
        renderUnit bootSide config.providers.services.log.commands name unit
      )
    ) bootSide
    // {
      ${rootTarget} = rootText;
    }
    # the top-level groups. system.slice and user.slice are systemd's own, replaced only to
    # carry settings.
    // lib.mapAttrs' (group: settings: lib.nameValuePair "${group}.slice" (sliceFor group settings)) (
      lib.filterAttrs (
        group: settings:
        !(lib.elem group [
          "system"
          "user"
        ])
        || settings != { }
      ) cfg.cgroups
    )
    // lib.optionalAttrs (shutdownScript != null) {
      ${latchService} = latchText;
    };

  # everything the root target wants
  wanted = lib.attrNames ourUnits;

  # ---- the system bus ----
  #
  # pid 1 only connects to the system bus once units named `dbus.socket` and `dbus.service` are
  # running. Without that connection, unprivileged `systemctl` fails, including the one a
  # session uses to start its user manager. harmonix's bus is `harmonix-dbus.service`, so both names
  # are provided here.
  #
  # `dbus.service` is a symlink to the real unit.
  busAlias = "${prefix}dbus.service";

  # A stub `dbus.socket` on an unused abstract address. harmonix's dbus binds its own socket, so
  # there is nothing to alias.
  #
  # `Service=` must name the bus: a socket only counts as running while its service runs.
  # Do not add `After=` on the bus. `Service=` already orders the socket first, and `After=`
  # creates a cycle that stops the bus from starting.
  busStubSocket = ''
    [Unit]
    Description=the name pid 1 looks for before it will use the system bus
    Documentation=man:systemd.socket(5)
    Requires=${busAlias}

    [Socket]
    ListenStream=@harmonix-systemd-bus-stub
    Service=${busAlias}
  '';

  # The dbus policy that lets pid 1 own `org.freedesktop.systemd1`. Only this file, not the
  # whole package, whose other names (login1, ...) elogind provides.
  busPolicy = pkgs.runCommandLocal "harmonix-systemd-bus-policy" { } ''
    mkdir -p $out/share/dbus-1/system.d
    ln -s ${scfg.package}/share/dbus-1/system.d/org.freedesktop.systemd1.conf \
      $out/share/dbus-1/system.d/
  '';

  # systemd's polkit actions, which polkit must know before the user-manager rule below can
  # apply. A missing action is also reported as "Access denied". Only this file, as with
  # `busPolicy`.
  polkitActions = pkgs.runCommandLocal "harmonix-systemd-polkit-actions" { } ''
    mkdir -p $out/share/polkit-1/actions
    ln -s ${scfg.package}/share/polkit-1/actions/org.freedesktop.systemd1.policy \
      $out/share/polkit-1/actions/
  '';

  # only with a dbus unit, or the alias would dangle
  busNames = bootSide ? dbus;

  unitDir = pkgs.runCommandLocal "harmonix-systemd-units" { } ''
    mkdir -p $out "$out/${rootTarget}.wants"

    for u in ${lib.escapeShellArgs upstreamUnits}; do
      src=${scfg.package}/example/systemd/system/"$u"
      if [ ! -e "$src" ]; then
        echo "harmonix systemd backend: ${scfg.package} ships no $u" >&2
        exit 1
      fi
      ln -s "$src" "$out/$u"
    done

    ${lib.concatStrings (
      lib.mapAttrsToList (
        file: text: "ln -s ${pkgs.writeText "harmonix-unit-${file}" text} $out/${file}\n"
      ) ourUnits
    )}

    # a symlink, not `--unit=`, so `default.target` works as usual in systemctl
    ln -s ${rootTarget} $out/default.target

    # the per-user manager template; sessions start and stop instances (see managerText)
    ${lib.optionalString (systemdUsers != { }) ''
      ln -s ${pkgs.writeText "harmonix-user-manager.service" managerText} \
        "$out/${managerUnit}.service"
    ''}

    # see busAlias
    ${lib.optionalString busNames ''
      ln -s ${busAlias} $out/dbus.service
      ln -s ${pkgs.writeText "harmonix-unit-dbus.socket" busStubSocket} $out/dbus.socket
      ln -s ../dbus.socket "$out/${rootTarget}.wants/dbus.socket"
    ''}

    ${lib.concatMapStrings (u: ''
      ln -s ../${u} "$out/${rootTarget}.wants/${u}"
    '') (lib.filter (u: u != rootTarget) wanted)}
  '';

  # ---- the shell side ----

  # configuration name to systemd unit name, for the scripts below
  nameMap = pkgs.writeText "harmonix-systemd-names" (
    lib.concatStrings (lib.mapAttrsToList (name: unit: "${name}\t${unitOf name unit}\n") bootSide)
  );

  systemctl = lib.getExe' scfg.package "systemctl";

  # The running generation's fingerprints, seeded at boot and updated by `switch.activate`.
  # Not in /etc, which a switch rewrites before the engine reads it.
  runFingerprints = "/run/harmonix-systemd-fingerprints";

  fingerprintDir = hlib.backends.fingerprintDir {
    name = "harmonix-systemd-fingerprints";
    inherit (cfg.switch) fingerprints;
    local = true;
  };

  # Our units' states in the contract's terms. `--plain` drops the bullet on failed units;
  # `--all` includes stopped ones.
  stateScript =
    name: scopeArgs:
    hlib.shell.write name ''
      ${systemctl} ${scopeArgs} list-units --all --plain --no-legend 'harmonix-*' 2>/dev/null |
        while read -r unit _load active sub _rest; do
          # skip this backend's internal units
          case "$unit" in
            ${rootTarget} | ${graphicalTarget} | ${latchService} | ${managerUnit}*) continue ;;
          esac

          name=''${unit#${prefix}}
          name=''${name%.service}
          name=''${name%.target}

          case "$active" in
            active)
              # `active (exited)` is a finished oneshot
              case "$sub" in
                exited) state='done' ;;
                *) state=running ;;
              esac
              ;;
            activating) state=starting ;;
            deactivating) state=stopping ;;
            inactive | failed) state=stopped ;;
            *) state=unknown ;;
          esac

          printf '%s\t%s\n' "$name" "$state"
        done
    '';

  # configuration name to unit name, for units in this generation
  lookup = ''
    unit_file() {
      ${lib.getExe' pkgs.busybox "awk"} -F'\t' -v n="$1" \
        '$1 == n { print $2; found = 1 } END { exit !found }' ${nameMap}
    }
  '';

  # for units no longer in this generation, ask systemd
  loaded = scopeArgs: ''
    loaded_file() {
      ${systemctl} ${scopeArgs} list-units --all --plain --no-legend \
        "${prefix}$1.service" "${prefix}$1.target" 2>/dev/null |
        ${lib.getExe' pkgs.busybox "awk"} '{ print $1; exit }'
    }
  '';

  # ---- the user role ----
  #
  # `systemd --user`, started by the session launcher (elogind does not start user managers).
  userDir = user: "harmonix-systemd/user/${user}";

  # A per-user unit path, set as $SYSTEMD_UNIT_PATH. It replaces the default path, so systemd's
  # own user units (`basic.target`, ...) must be listed too.
  userUnitPath = user: "/etc/${userDir user}:${scfg.package}/example/systemd/user";

  # ---- the per-user manager ----
  #
  # `systemd --user` needs a cgroup it owns, which only pid 1 can delegate. So it runs as a
  # system unit with `User=` and `Delegate=`, modelled on `user@.service`. Nothing wants it:
  # the session starts and stops it.
  managerUnit = "harmonix-user-manager@";
  managerFor = user: "${managerUnit}${user}.service";

  # Instances are named by user, not uid, because the polkit rule below matches on the name.

  # Sets $XDG_RUNTIME_DIR, which `systemd --user` requires. The uid is not known at evaluation
  # time and `%U` is 0 in a system unit, so it is looked up at runtime (already as the user).
  # `exec`, so `READY=1` comes from the main pid; a child's is ignored.
  managerExec = hlib.shell.write "systemd-user-manager" ''
    XDG_RUNTIME_DIR=/run/user/$(${lib.getExe' pkgs.busybox "id"} -u)
    export XDG_RUNTIME_DIR
    exec ${scfg.package}/lib/systemd/systemd --user
  '';

  # the unit that creates the runtime directory; the manager is ordered after it
  runtimeDirUnit = user: "user-runtime-dir--${user}";

  managerText = ''
    [Unit]
    Description=harmonix user service manager for %i

    # survive `systemctl isolate`, as user@.service does
    IgnoreOnIsolate=yes

    # the runtime directory first. Not `BindsTo=` as user@.service uses, which would stop the
    # manager when the directory unit exits.
    Requires=${prefix}${runtimeDirUnit "%i"}.service
    After=${prefix}${runtimeDirUnit "%i"}.service

    [Service]
    User=%i
    Type=notify

    # hand the cgroup to %i, with the manager already in init.scope
    Delegate=yes
    DelegateSubgroup=init.scope
    Slice=user-%i.slice

    Environment=SYSTEMD_UNIT_PATH=${userUnitPath "%i"}

    # sets $XDG_RUNTIME_DIR; see managerExec
    ExecStart=${managerExec}

    # TERM only the manager, so it stops the user's units in order
    KillMode=mixed
    TimeoutStopSec=120s

    TasksMax=infinity
    KeyringMode=inherit

    StandardOutput=${scfg.standardOutput}
    StandardError=${scfg.standardOutput}
  '';

  # The session runs `systemctl start --wait`, which blocks while the manager runs, and stops it
  # with `systemctl stop`. The stop job runs in pid 1, so it completes even if the launcher kills
  # the client after five seconds.
  managerStart = user: [
    systemctl
    "start"
    "--wait"
    (managerFor user)
  ];
  managerStop = user: [
    systemctl
    "stop"
    (managerFor user)
  ];

  # ---- the graphical tree ----
  #
  # A user has one `systemd --user`, so their graphical tree is a target in it, started when the
  # session has a display.
  graphicalTarget = "${prefix}graphical.target";

  targetOf = tree: if tree.scope == "graphical" then graphicalTarget else rootTarget;

  graphicalText = ''
    [Unit]
    Description=harmonix graphical session
  '';

  # What of the session's environment the graphical units get. The manager is a system unit, so
  # it inherits nothing from the session.
  displayVariables = [
    "WAYLAND_DISPLAY"
    "DISPLAY"
  ];

  graphicalVariables =
    user:
    lib.unique (
      displayVariables
      ++ [
        "XAUTHORITY"
        "DBUS_SESSION_BUS_ADDRESS"
        "XDG_CURRENT_DESKTOP"
        "XDG_SESSION_DESKTOP"
        "XDG_SESSION_TYPE"
        "XDG_SESSION_ID"
      ]
      ++ lib.attrNames cfg.users.${user}.sessionVariables
    );

  # Starts the target, then holds until TERM, and stops it. Not `systemctl start --wait`: that
  # talks to the manager over the session bus, which it is not on, rather than its own socket.
  graphicalSupervisor =
    tree:
    userScript "systemd-user-graphical" tree.user ''
      # the login tree's supervisor is starting the manager
      until ${systemctl} --user show-environment >/dev/null 2>&1; do
        ${lib.getExe' pkgs.busybox "sleep"} 0.1
      done

      # the units by name too: systemctl waits only for the units it is given
      stop() {
        ${systemctl} --user stop ${graphicalTarget} ${lib.escapeShellArgs (lib.mapAttrsToList unitOf tree.units)}
        ${systemctl} --user unset-environment ${lib.concatStringsSep " " displayVariables}
        kill $! 2>/dev/null
        exit 0
      }
      trap stop TERM

      set --
      ${lib.concatMapStrings (name: ''
        [ -z "''${${name}+set}" ] || set -- "$@" ${name}
      '') (graphicalVariables tree.user)}
      ${systemctl} --user import-environment "$@" || exit 1
      ${systemctl} --user start ${graphicalTarget} || exit 1

      while :; do
        ${lib.getExe' pkgs.busybox "sleep"} infinity &
        wait $!
      done
    '';

  userUnitDir =
    user:
    let
      trees = cfg.user.treesOf user;
      unitsIn =
        tree:
        lib.mapAttrs' (
          name: unit: lib.nameValuePair (unitOf name unit) (renderUserUnit tree name unit)
        ) tree.units;
    in
    pkgs.runCommandLocal "harmonix-systemd-units-${user}" { } ''
      mkdir -p $out "$out/${rootTarget}.wants" "$out/${graphicalTarget}.wants"

      ${lib.concatStrings (
        lib.mapAttrsToList
          (file: text: "ln -s ${pkgs.writeText "harmonix-user-unit-${user}-${file}" text} $out/${file}\n")
          (
            lib.mergeAttrsList (map unitsIn trees)
            // {
              ${rootTarget} = rootText;
              ${graphicalTarget} = graphicalText;
            }
          )
      )}

      ln -s ${rootTarget} $out/default.target

      ${lib.concatMapStrings (
        tree:
        lib.concatMapStrings (file: ''
          ln -s ../${file} "$out/${targetOf tree}.wants/${file}"
        '') (lib.attrNames (unitsIn tree))
      ) trees}
    '';

  # systemctl and inspection tools only. The full package's udevadm, loginctl and
  # systemd-tmpfiles collide with eudev, elogind and nixos-compat. No journalctl: no journal.
  systemdTools = pkgs.runCommandLocal "systemd-tools" { } ''
    mkdir -p $out/bin
    for b in systemctl systemd-analyze systemd-cgls systemd-cgtop systemd-run \
             systemd-notify systemd-escape systemd-delta systemd-id128; do
      [ -e ${scfg.package}/bin/"$b" ] && ln -s ${scfg.package}/bin/"$b" $out/bin/"$b"
    done
    true
  '';

  # Reaches a user's manager through its socket in $XDG_RUNTIME_DIR. `systemctl --user -M`
  # needs machined, which harmonix does not run. The uid is looked up at runtime, as it may be
  # allocated on activation.
  userScript =
    name: user: body:
    hlib.shell.write "${name}-${user}" ''
      uid=$(${lib.getExe' pkgs.busybox "id"} -u ${lib.escapeShellArg user}) || exit 1
      export XDG_RUNTIME_DIR=/run/user/$uid
      ${body}
    '';
in
{
  options.providers.services = {
    backend = lib.mkOption {
      type = lib.types.enum [ "systemd" ];
    };

    # it has a per-user mode: `user.implementations.systemd` below
    user.backend = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum [ "systemd" ]);
    };
  };

  config = lib.mkMerge [
    (lib.mkIf (cfg.backend == "systemd") {
      # no initrd mode of its own yet
      providers.services.initrd.backend = lib.mkDefault "harmonix-rc";

      # everything but `s6` readiness
      providers.services.features.native = {
        startTimeout = true;
        stopTimeout = true;

        readiness = [
          "notify"
          "fork"
          "waitFor.pidfile"
        ];

        user = true;
        group = true;
        path = true;

        # its own cgroups: a unit's goes in its parent's
        cgroups = true;
      };

      # harmonix's probes, through hlib.readiness.scriptFor
      providers.services.features.emulated.readiness = [
        "waitFor.socket"
        "waitFor.path"
        "waitFor.check"
      ];

      providers.services.pid1.exec = [ "${scfg.package}/lib/systemd/systemd" ];

      # Fingerprints are seeded here, at boot, not in activation, which also runs on switch.
      #
      # systemd mounts /dev/pts, /dev/shm and /sys/fs/cgroup itself. /dev/mqueue is a unit we
      # do not link, so harmonix-init mounts it.
      providers.services.initPaths = {
        ${runFingerprints}.copy = {
          from = fingerprintDir;
          writable = true;
        };

        "/sys/fs/cgroup" = null;
        "/dev/pts" = null;
        "/dev/shm" = null;
      }
      // lib.getAttrs [ "/dev/mqueue" ] hlib.backends.initPaths;

      # Generators masked, as systemd reads them: a link to /dev/null in /etc. Each duplicates
      # something harmonix does (filesystems, swap, gettys, crypt devices) or waits on `.device`
      # units, which systemd only gets from devices its own udev rules tag. eudev tags none, so
      # an fstab entry by PARTUUID hung boot for 90s waiting for a device already there.
      environment.etc =
        lib.listToAttrs (
          map (g: lib.nameValuePair "systemd/system-generators/${g}" { source = "/dev/null"; }) [
            "systemd-fstab-generator"
            "systemd-gpt-auto-generator"
            "systemd-getty-generator"
            "systemd-cryptsetup-generator"
            "systemd-veritysetup-generator"
            "systemd-integritysetup-generator"
            "systemd-clonesetup-generator"
            "systemd-hibernate-resume-generator"
            "systemd-tpm2-generator"
            "systemd-imds-generator"
            "systemd-ssh-generator"
          ]
        )
        // {
          "systemd/system".source = unitDir;
        };

      # see busPolicy
      services.dbus.packages = lib.mkIf busNames [ busPolicy ];

      environment.systemPackages = [ systemdTools ];

      providers.services.ctl.status = toString (stateScript "systemd-status" "");

      providers.services.pid1.shutdownCommands = {
        poweroff = "${systemctl} poweroff";
        reboot = "${systemctl} reboot";
        halt = "${systemctl} halt";
      };

      providers.services.switch = {
        list = hlib.shell.write "systemd-list" ''
          # not running, as when switching in from another backend: nothing of it runs
          [ -d /run/systemd/system ] || exit 0

          # a failed query must fail the switch, not read as "nothing runs"
          listed=$(${systemctl} list-units --plain --no-legend --state=active 'harmonix-*') || {
            echo "systemd-list: systemctl list-units failed" >&2
            exit 1
          }
          printf '%s\n' "$listed" |
            while read -r unit _rest; do
              case "$unit" in
                ${rootTarget} | ${graphicalTarget} | ${latchService} | ${managerUnit}*) continue ;;
              esac

              name=''${unit#${prefix}}
              name=''${name%.service}
              name=''${name%.target}

              # A unit with no recorded fingerprint (e.g. started by hand) is still listed, as
              # `unknown`, so the engine reconciles it.
              fp=${runFingerprints}/"$name"
              if [ -e "$fp" ]; then
                printf '%s\t%s\n' "$name" "$(${lib.getExe' pkgs.busybox "cat"} "$fp")"
              else
                printf '%s\tunknown\n' "$name"
              fi
            done
        '';

        activate = hlib.shell.write "systemd-activate" ''
          export PATH=${lib.makeBinPath [ pkgs.busybox ]}:$PATH
          ${lookup}

          # activation has just replaced the unit files
          ${systemctl} daemon-reload

          while read -r name; do
            unit=$(unit_file "$name") || {
              echo "systemd-activate: no unit for $name" >&2
              continue
            }

            ${systemctl} start "$unit" || echo "start $name failed" >&2

            # record the fingerprint after starting, so a failed start is not recorded
            if [ -e ${fingerprintDir}/"$name" ]; then
              mkdir -p ${runFingerprints}
              cp -f ${fingerprintDir}/"$name" ${runFingerprints}/"$name"
            fi
          done
        '';

        # `--job-mode=ignore-requirements`: an explicit stop would otherwise also stop every
        # unit that `Requires=` it. Ordering dependencies are kept.
        deactivate = hlib.shell.write "systemd-deactivate" ''
          export PATH=${lib.makeBinPath [ pkgs.busybox ]}:$PATH
          ${loaded ""}

          while read -r name; do
            unit=$(loaded_file "$name")
            if [ -z "$unit" ]; then
              rm -f ${runFingerprints}/"$name"
              continue
            fi

            ${systemctl} stop --job-mode=ignore-requirements "$unit" ||
              echo "stop $name failed" >&2

            rm -f ${runFingerprints}/"$name"
          done

          ${systemctl} daemon-reload
        '';
      };
    })

    # systemd supervising users' trees. Only with systemd as pid 1: `systemd --user` needs the
    # /run/systemd/system marker and a cgroup delegated by pid 1.
    (lib.mkIf (systemdUsers != { }) {
      assertions = [
        {
          assertion = cfg.backend == "systemd";
          message = ''
            systemd supervises the trees of ${lib.concatStringsSep ", " (lib.attrNames systemdUsers)}, but
            providers.services.backend is "${cfg.backend}".

            `systemd --user` needs systemd as pid 1 here. Set providers.services.backend =
            "systemd" as well, or give those users another backend such as dinit, which works
            with any pid 1.
          '';
        }

        # the session asks pid 1 to start the manager unit, which polkit authorises
        {
          assertion = config.services.polkit.enable;
          message = ''
            systemd supervises the trees of ${lib.concatStringsSep ", " (lib.attrNames systemdUsers)}, which
            needs services.polkit.enable.

            Each user's manager is a system unit their session asks pid 1 to start. polkit
            authorises that, with a rule allowing each user only their own manager.
          '';
        }
      ];

      # each user may start, stop or restart only their own manager
      services.polkit.extraConfig = ''
        // harmonix: let a user start and stop their own service manager, and nothing else.
        polkit.addRule(function (action, subject) {
          if (action.id !== "org.freedesktop.systemd1.manage-units") {
            return polkit.Result.NOT_HANDLED;
          }

          var verb = action.lookup("verb");
          if (verb !== "start" && verb !== "stop" && verb !== "restart") {
            return polkit.Result.NOT_HANDLED;
          }

          var unit = action.lookup("unit");
        ${lib.concatMapStrings (user: ''
          if (unit === ${builtins.toJSON (managerFor user)}
              && subject.user === ${builtins.toJSON user}) {
            return polkit.Result.YES;
          }
        '') (lib.attrNames systemdUsers)}
          return polkit.Result.NOT_HANDLED;
        });
      '';

      environment.etc = lib.concatMapAttrs (user: _: {
        "${userDir user}".source = userUnitDir user;
      }) systemdUsers;

      environment.systemPackages = [
        systemdTools
        polkitActions
      ];

      # /run/user/<uid>, which `systemd --user` needs. elogind usually creates it via PAM; this
      # covers sessions that skip PAM. Idempotent.
      providers.services.units = lib.mapAttrs' (
        user: _:
        lib.nameValuePair (runtimeDirUnit user) {
          description = "runtime directory for ${user}";
          requires = [ "tmpfiles-setup" ];
          type.oneshot.command = hlib.shell.write "user-runtime-dir-${user}" ''
            uid=$(${lib.getExe' pkgs.busybox "id"} -u ${lib.escapeShellArg user}) || exit 1
            ${lib.getExe' pkgs.busybox "mkdir"} -p /run/user/"$uid"
            ${lib.getExe' pkgs.busybox "chown"} ${lib.escapeShellArg user} /run/user/"$uid"
            ${lib.getExe' pkgs.busybox "chmod"} 0700 /run/user/"$uid"
          '';
        }
      ) systemdUsers;
    })

    {
      providers.services.user.implementations.systemd = {
        # the login tree is the manager, and the graphical tree a target in it
        supervisor.command =
          tree:
          if tree.scope == "graphical" then [ "${graphicalSupervisor tree}" ] else managerStart tree.user;
        supervisor.stop = tree: if tree.scope == "graphical" then null else managerStop tree.user;

        # maps the configuration's unit name to systemd's
        ctl =
          tree:
          toString (
            userScript "systemd-user-ctl" tree.user ''
              ${loaded "--user"}

              unit=$(loaded_file "$2")
              [ -n "$unit" ] || unit="${prefix}$2.service"
              exec ${systemctl} --user "$1" "$unit"
            ''
          );

        # the manager lists every unit it has, so each tree's are picked out
        status =
          tree:
          toString (
            userScript "systemd-user-status-${tree.scope}" tree.user ''
              ${stateScript "systemd-user-state" "--user"} | while IFS= read -r line; do
                case "''${line%%[[:space:]]*}" in
                  ${lib.concatStringsSep " | " (map lib.escapeShellArg (lib.attrNames tree.units ++ [ "" ]))})
                    printf '%s\n' "$line"
                    ;;
                esac
              done
            ''
          );
      };

    }
  ];
}
