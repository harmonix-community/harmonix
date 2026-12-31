# A providers.services implementation backed by perp (pkgs/perp). It is not PID 1: it runs under
# a minimal init chosen with providers.init.backend, such as sinit or nxinit.
#
# Each unit is a perp service directory under /run/perp, copied there from the store at boot
# because perp marks a service active with the directory's sticky bit. Its rc.main waits for the
# units it requires, runs the command, and writes a latch in /run/perp-latch once ready.
# Oneshots use perp's flag.once. Output goes to the unit's logger through rc.log.
#
# A user's tree is the same, under /run/user-services/<user>, with perpd started by the session.
#
# No notify/s6 or pidfile readiness, no start/stop timeouts.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.providers.services;

  inherit (import ./tree.nix { inherit pkgs lib hlib; })
    perp
    bin
    toolsPath
    keepPath
    treeFor
    ;

  # ---- the system tree ----

  base = "/run/perp";
  control = "/run/perp-control";
  latchDir = "/run/perp-latch";

  system = treeFor {
    label = "services";
    inherit base control latchDir;
    inherit (cfg) units;
    logCommands = cfg.log.commands;
    fingerprintOf = name: cfg.switch.fingerprints.${name};
    cgroups = { };
  };

  inherit (system) tree;

  child = hlib.shell.write "perp-child" ("${keepPath}\n${toolsPath}\n" + system.startPerpd);

  shutdownScript = hlib.shutdown.scriptFor cfg;

  stop = hlib.shell.write "perp-stop" ''
    ${toolsPath}
    pid=$(tr -cd '0-9' < ${control}/perpd.pid 2>/dev/null)
    if [ -n "$pid" ] && kill -TERM "$pid" 2>/dev/null; then
      # perpd stops every service, then exits. Give up after 10s; the reboot follows anyway.
      for _ in $(seq 100); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
    fi
    ${lib.optionalString (shutdownScript != null) shutdownScript}
  '';

  # ---- a user's tree ----

  inherit (hlib.backends) userRoot;

  userTree =
    user:
    let
      u = cfg.users.${user};
    in
    treeFor {
      label = "user-${user}";
      base = "${userRoot user}/perp";
      control = "${userRoot user}/perp-control";
      latchDir = "${userRoot user}/latch";
      inherit (u) units;
      logCommands = u.log.commands;
      cgroups = { inherit user; };
      # users' units are not switched
      fingerprintOf = name: name;
    };

  # What a session runs. A lock, so a second session for the user starts nothing; then a fresh
  # copy of the tree and no latches from the last session. perpd stops every service on TERM.
  userSupervisor =
    user:
    let
      t = userTree user;
      root = userRoot user;
    in
    toString (
      hlib.shell.write "perp-user-${user}" ''
        set -e
        ${keepPath}
        ${toolsPath}
        mkdir -p ${root}
        exec 9>${root}/lock
        if ! ${lib.getExe' pkgs.busybox "flock"} -n 9; then
          echo "perp: a tree for ${user} is already running" >&2
          exit 1
        fi
        chmod -R u+w ${root}/perp 2>/dev/null || :
        rm -rf ${root}/perp ${root}/latch
        cp -rL ${t.tree} ${root}/perp
        chmod -R u+w ${root}/perp
        ${t.startPerpd}
      ''
    );

  # `<verb> <unit>`, translated to perpctl's up and down
  userCtl =
    user:
    toString (
      hlib.shell.write "perp-user-ctl-${user}" ''
        verb="$1"
        shift
        ctl() { ${bin "perpctl"} -b ${userRoot user}/perp "$@" > /dev/null; }
        case "$verb" in
          start) ctl u "$@" ;;
          stop) ctl d "$@" ;;
          restart)
            ctl d "$@"
            ctl u "$@"
            ;;
          status) exec ${(userTree user).status} ;;
          *)
            echo "perp: unknown verb $verb" >&2
            exit 2
            ;;
        esac
      ''
    );
in
{
  options.providers.services = {
    backend = lib.mkOption {
      type = lib.types.enum [ "perp" ];
    };

    # it has a per-user mode: `user.implementations.perp` below
    user.backend = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum [ "perp" ]);
    };
  };

  config = lib.mkMerge [
    {
      providers.services.user.implementations.perp = {
        supervisor.command = user: [ (userSupervisor user) ];
        ctl = userCtl;
        status = user: (userTree user).status;
      };

      providers.services.units = hlib.backends.userRootUnits "service directory" (
        cfg.user.usersOf "perp"
      );
    }

    (lib.mkIf (cfg.backend == "perp") {
      providers.services.features.native = {
        startTimeout = false;
        stopTimeout = false;

        # no pidfile: perp would restart a forking daemon forever
        readiness = [
          "fork"
        ];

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

      providers.services.pid1.hosted = {
        child = toString child;
        stop = toString stop;
      };

      providers.services.initPaths.${base}.copy = {
        from = tree;
        writable = true;
      };

      environment.systemPackages = [ perp ];

      providers.services.switch = {
        list = hlib.shell.write "perp-list" ''
          ${toolsPath}
          for d in ${base}/*/; do
            # sticky: perp's mark of an active service
            [ -n "$(find "$d" -maxdepth 0 -perm -1000)" ] || continue
            name=$(basename "$d")
            printf '%s\t%s\n' "$name" "$(cat "$d/fingerprint" 2>/dev/null || echo unknown)"
          done
        '';

        activate = hlib.shell.write "perp-activate" ''
          ${toolsPath}
          while read -r name; do
            [ -d ${tree}/"$name" ] || continue
            rm -rf ${base}/"$name"
            cp -rL ${tree}/"$name" ${base}/"$name"
            chmod -R u+w ${base}/"$name"
            ${bin "perpctl"} -b ${base} A "$name" > /dev/null || echo "  start $name failed" >&2
          done
        '';

        deactivate = hlib.shell.write "perp-deactivate" ''
          ${toolsPath}
          while read -r name; do
            ${bin "perpctl"} -b ${base} X "$name" > /dev/null || echo "  stop $name failed" >&2
            for _ in $(seq 100); do ${bin "perpok"} -b ${base} "$name" 2>/dev/null || break; sleep 0.1; done
            rm -rf ${base}/"$name"
            rm -f ${latchDir}/"$name".ready
          done
        '';
      };

      # unit states for initctl
      providers.services.ctl.status = system.status;
    })
  ];
}
