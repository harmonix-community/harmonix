# harmonix-rc's JSON manifests (the system's, the initrd's, a user's tree) and the commands that
# run them: under PID 1, for switch and status, and in a user's session.
{
  pkgs,
  lib,
  hlib,
}:
let

  harmonixRc = lib.getExe hlib.packages.harmonix.harmonix-rc;

  inherit (hlib.units) kindOf variantOf;
  inherit (hlib.backends) userRoot;

  userLatchDir = user: "${userRoot user}/latch";

  # `tree` is providers.services, its `initrd`, or one of its `user.trees`. Its state goes in
  # `latchDir`, whose layout switch and `status` read: see pkgs/harmonix/crates/rc/src/latch.rs.
  # The defaults suit a booted system.
  manifestWith =
    latchDir: tree:
    {
      fingerprintOf ? name: name,
      shutdownCommand ? null,
      # runs unit commands, which are command lines
      shell ? hlib.shell.sh,
      # drops privileges for `user`/`group`, including supplementary groups
      chpst ? lib.getExe' pkgs.runit "chpst",
      pathOf ? unit: map (p: "${lib.getBin p}/bin") unit.path,
      # the scope hlib.emulation places units in (`{ }` for the system, `{ user = name; }` for a
      # user's tree), or null for none
      cgroups ? null,
      commandOf ?
        _: _: command:
        command,
    }:
    let
      unitJson =
        name: unit:
        let
          kind = kindOf unit;
          v = variantOf unit;
          readiness = if kind == "service" then v.readiness else { };
        in
        {
          fingerprint = fingerprintOf name;
          inherit kind;
          # `init` leaves it to `activate`
          held = lib.elem name (tree.graphical or [ ]);
          inherit (unit)
            requires
            user
            group
            environment
            ;
          command = commandOf name kind v.command;
          path = pathOf unit;
          # null for `fork` and `s6`; `notify` is unsupported
          readiness_command = if kind == "service" then hlib.readiness.scriptFor name readiness else null;
          # the flag naming the descriptor, "" for none
          readiness_s6 = if readiness ? s6 then lib.defaultTo "" readiness.s6.flag else null;
          log_command = tree.log.commands.${name};
          cgroup_enter =
            let
              enter = if cgroups == null then "" else hlib.emulation.cgroupEnter cgroups name unit;
            in
            if enter == "" then null else lib.removeSuffix " " enter;
          # services only: a oneshot has no stop to clear it at
          cgroup_kill =
            let
              kill = if cgroups == null then null else hlib.emulation.cgroupKill cgroups name unit;
            in
            if kill == null || kind != "service" then null else lib.splitString " " kill;
        };
    in
    pkgs.writeText "harmonix-rc-manifest.json" (
      builtins.toJSON {
        latch_dir = latchDir;
        inherit shell chpst;
        shutdown_command = shutdownCommand;
        # shutdown units run from `shutdown_command` instead
        units = lib.mapAttrs unitJson (hlib.shutdown.bootSideOf tree.units);
      }
    );

  # The graph is resolved here, so nothing is ordered at boot.
  manifestFor =
    cfg:
    manifestWith "/run/providers-services" cfg {
      fingerprintOf = name: cfg.switch.fingerprints.${name};
      shutdownCommand = hlib.shutdown.scriptFor cfg;
      cgroups = { };
    };

  # Apart from the system's, since /run moves to the system with switch_root. busybox's shell and
  # chpst, packages on the initramfs PATH (boot.initrd.path), and a failed oneshot runs
  # `failureCommand`.
  initrdManifestFor =
    cfg:
    manifestWith "/run/initrd-services" cfg {
      shell = "/bin/sh";
      chpst = "/bin/chpst";
      pathOf = _: [ ];
      commandOf =
        name: kind: command:
        if kind == "oneshot" then
          "(\n${command}\n) || ${cfg.failureCommand} ${lib.escapeShellArg "${name} failed"}"
        else
          command;
    };

  # Users have no shutdown units, and their units are not switched.
  userManifestFor =
    user: u:
    manifestWith (userLatchDir user) u {
      cgroups = { inherit user; };
    };

  # `child` never returns; `stop` stops every unit and returns.
  hostedWith = manifest: {
    child = "${harmonixRc} init ${manifest}";
    stop = "${harmonixRc} stop ${manifest}";
  };
in
{
  hostedFor = cfg: hostedWith (manifestFor cfg);
  initrdHostedFor = cfg: hostedWith (initrdManifestFor cfg);

  switchFor =
    cfg:
    lib.genAttrs [ "list" "activate" "deactivate" ] (
      verb:
      hlib.shell.wrap "harmonix-rc-${verb}" [
        harmonixRc
        verb
        "${manifestFor cfg}"
      ]
    );

  statusFor = cfg: "${harmonixRc} status ${manifestFor cfg}";

  # The providers.services.user.implementations entry. Each user's harmonix-rc runs in their
  # session, as them, with its state in userRoot.
  userImplementationFor =
    trees:
    let
      manifest = user: userManifestFor user trees.${user};

      # a harmonix-rc subcommand on the user's graphical units
      onGraphical = user: name: before: verb: [
        "${hlib.shell.write "harmonix-rc-graphical-${name}-${user}" ''
          ${before}
          printf '%s\n' ${lib.concatStringsSep " " trees.${user}.graphical} |
            ${harmonixRc} ${verb} ${manifest user}
        ''}"
      ];
    in
    {
      # A lock, so a second session for the user starts nothing. The last session's latches are
      # cleared: a stale `.stop` would keep a unit from restarting, a stale `.ready` would release
      # its dependants early.
      supervisor.command = user: [
        (toString (
          hlib.shell.write "harmonix-rc-user-${user}" ''
            set -e
            ${lib.getExe' pkgs.busybox "mkdir"} -p ${userLatchDir user}
            exec 9>${userRoot user}/lock
            if ! ${lib.getExe' pkgs.busybox "flock"} -n 9; then
              echo "harmonix-rc: a tree for ${user} is already running" >&2
              exit 1
            fi
            ${lib.getExe' pkgs.busybox "rm"} -f ${userLatchDir user}/*.ready ${userLatchDir user}/*.stop ${userLatchDir user}/*.pid ${userLatchDir user}/init
            exec ${harmonixRc} init ${manifest user}
          ''
        ))
      ];

      # stops the units in order; the launcher then kills `init`
      supervisor.stop = user: [
        harmonixRc
        "stop"
        "${manifest user}"
      ];

      # `init` writes the file once it has started the login units
      graphical.open =
        user:
        onGraphical user "open" ''
          until [ -e ${userLatchDir user}/init ]; do ${lib.getExe' pkgs.busybox "sleep"} 0.1; done
        '' "activate";
      graphical.close = user: onGraphical user "close" "" "deactivate";

      status = user: "${harmonixRc} status ${manifest user}";

      # `<verb> <unit>...`, as harmonix-rc's activate and deactivate
      ctl =
        user:
        toString (
          hlib.shell.write "harmonix-rc-user-ctl-${user}" ''
            rc() {
              cmd="$1"
              shift
              printf '%s\n' "$@" | ${harmonixRc} "$cmd" ${manifest user}
            }
            verb="$1"
            shift
            case "$verb" in
              start) rc activate "$@" ;;
              stop) rc deactivate "$@" ;;
              restart)
                rc deactivate "$@"
                rc activate "$@"
                ;;
              status) exec ${harmonixRc} status ${manifest user} ;;
              *)
                echo "harmonix-rc: unknown verb $verb" >&2
                exit 2
                ;;
            esac
          ''
        );
    };

  nativeFeatures = {
    # stopping is TERM then KILL on a fixed schedule
    startTimeout = false;
    stopTimeout = false;

    # no pidfile: the respawn loop would restart a forking daemon forever
    readiness = [
      "fork"
      "s6"
    ];

    user = true;
    group = true;
    path = true;

    cgroups = false;
  };

  # harmonix's probes, through hlib.readiness.scriptFor
  emulatedReadiness = [
    "waitFor.socket"
    "waitFor.path"
    "waitFor.check"
  ];
}
