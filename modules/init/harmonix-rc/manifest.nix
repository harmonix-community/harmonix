# harmonix-rc's JSON manifests (the system's, the initrd's, a user's tree) and the commands that
# run them: under PID 1, for switch and status, and in a user's session.
{
  pkgs,
  lib,
}:
let
  readinessLib = import ../../providers/services/readiness.nix { inherit pkgs lib; };
  shutdownLib = import ../../providers/services/shutdown.nix { inherit pkgs lib; };

  harmonixRc = lib.getExe (pkgs.callPackage ../../../pkgs/harmonix { }).harmonix-rc;

  kindOf = unit: lib.head (lib.attrNames unit.type);
  variantOf = unit: unit.type.${kindOf unit};

  userRoot = user: "/run/user-services/${user}";
  userLatchDir = user: "${userRoot user}/latch";

  # `tree` is providers.services, its `initrd`, or one of its `users`. Its state goes in
  # `latchDir`, whose layout switch and `status` read: see pkgs/harmonix/crates/rc/src/latch.rs.
  # The defaults suit a booted system.
  manifestWith =
    latchDir: tree:
    {
      fingerprintOf ? name: name,
      shutdownCommand ? null,
      # runs unit commands, which are command lines
      shell ? lib.getExe pkgs.bash,
      # drops privileges for `user`/`group`, including supplementary groups
      chpst ? lib.getExe' pkgs.runit "chpst",
      pathOf ? unit: map (p: "${lib.getBin p}/bin") unit.path,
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
          inherit (unit)
            requires
            user
            group
            environment
            ;
          command = commandOf name kind v.command;
          path = pathOf unit;
          # null for `fork` and `s6`; `notify` is unsupported
          readiness_command = if kind == "service" then readinessLib.scriptFor name readiness else null;
          # the flag naming the descriptor, "" for none
          readiness_s6 = if readiness ? s6 then lib.defaultTo "" readiness.s6.flag else null;
          log_command = tree.log.commands.${name};
        };
    in
    pkgs.writeText "harmonix-rc-manifest.json" (
      builtins.toJSON {
        latch_dir = latchDir;
        inherit shell chpst;
        shutdown_command = shutdownCommand;
        # shutdown units run from `shutdown_command` instead
        units = lib.mapAttrs unitJson (shutdownLib.bootSideOf tree.units);
      }
    );

  # The graph is resolved here, so nothing is ordered at boot.
  manifestFor =
    cfg:
    manifestWith "/run/providers-services" cfg {
      fingerprintOf = name: cfg.switch.fingerprints.${name};
      shutdownCommand = shutdownLib.scriptFor cfg;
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
  userManifestFor = user: u: manifestWith (userLatchDir user) u { };

  # `child` never returns; `stop` stops every unit and returns.
  hostedWith = manifest: {
    child = "${harmonixRc} init ${manifest}";
    stop = "${harmonixRc} stop ${manifest}";
  };
in
{
  inherit userRoot;

  hostedFor = cfg: hostedWith (manifestFor cfg);
  initrdHostedFor = cfg: hostedWith (initrdManifestFor cfg);

  switchFor =
    cfg:
    lib.genAttrs [ "list" "activate" "deactivate" ] (
      verb:
      pkgs.writeShellScript "harmonix-rc-${verb}" ''
        exec ${harmonixRc} ${verb} ${manifestFor cfg}
      ''
    );

  statusFor = cfg: "${harmonixRc} status ${manifestFor cfg}";

  # The providers.services.user.implementations entry. Each user's harmonix-rc runs in their
  # session, as them, with its state in userRoot.
  userImplementationFor =
    users:
    let
      manifest = user: userManifestFor user users.${user};
    in
    {
      # A lock, so a second session for the user starts nothing. The last session's latches are
      # cleared: a stale `.stop` would keep a unit from restarting, a stale `.ready` would release
      # its dependants early.
      supervisor.command = user: [
        (toString (
          pkgs.writeShellScript "harmonix-rc-user-${user}" ''
            set -e
            ${lib.getExe' pkgs.coreutils "mkdir"} -p ${userLatchDir user}
            exec 9>${userRoot user}/lock
            if ! ${lib.getExe' pkgs.util-linux "flock"} -n 9; then
              echo "harmonix-rc: a tree for ${user} is already running" >&2
              exit 1
            fi
            ${lib.getExe' pkgs.coreutils "rm"} -f ${userLatchDir user}/*.ready ${userLatchDir user}/*.stop ${userLatchDir user}/*.pid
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

      status = user: "${harmonixRc} status ${manifest user}";

      # `<verb> <unit>...`, as harmonix-rc's activate and deactivate
      ctl =
        user:
        toString (
          pkgs.writeShellScript "harmonix-rc-user-ctl-${user}" ''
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

  supportedFeatures = {
    # stopping is TERM then KILL on a fixed schedule
    startTimeout = false;
    stopTimeout = false;

    # no pidfile: the respawn loop would restart a forking daemon forever
    readiness = [
      "fork"
      "s6"
      "waitFor.socket"
      "waitFor.path"
      "waitFor.check"
    ];

    user = true;
    group = true;
    path = true;
  };
}
