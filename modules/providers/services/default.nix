{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.providers.services;
  initCfg = config.providers.init;

  # `initPaths` as `{ path, kind, value }`, `kind` being the entry's tag
  requestedInitPaths = lib.mapAttrsToList (
    path: entry:
    let
      kind = lib.head (lib.attrNames entry);
    in
    {
      inherit path kind;
      value = entry.${kind};
    }
  ) (lib.filterAttrs (_: entry: entry != null) cfg.initPaths);

  # shallowest first, so a parent exists before its children
  byDepth =
    pathOf:
    let
      depth = p: lib.length (lib.splitString "/" p);
    in
    lib.sort (
      a: b:
      if depth (pathOf a) != depth (pathOf b) then
        depth (pathOf a) < depth (pathOf b)
      else
        pathOf a < pathOf b
    );

  # falls back to /home/<user> for users not declared in users.users
  homeOf = u: config.users.users.${u}.home or "/home/${u}";

  # the preamble the kernel runs before any backend: see pkgs/harmonix/crates/init
  harmonixInit = hlib.packages.harmonix.harmonix-init;

  # the same waiting a service's `waitFor` readiness does, handed to modules as commands

  # the unit's `type.service`, or `{ }` for other kinds
  serviceOf = unit: unit.type.service or { };

  inherit (hlib.types) program;

  # Exec wrappers, not symlinks: a command may carry arguments (openrc's is
  # `openrc-shutdown --poweroff now`). Compiled where the program is in the store; a shell shim
  # where it is only there at runtime (s6-linux-init's /s6-linux-init/bin).
  shutdownPackage = pkgs.runCommand "services-shutdown-commands" { } (
    ''
      mkdir -p $out/bin
    ''
    + lib.concatStrings (
      lib.mapAttrsToList (
        name: command:
        let
          argv = lib.filter (w: w != "") (lib.splitString " " command);
        in
        # plain words only: anything a shell would interpret stays with the shell shim
        if
          lib.hasPrefix builtins.storeDir (lib.head argv)
          && builtins.match ".*[\"'\\$`;&|<>(){}*?~].*" command == null
        then
          ''
            ln -s ${hlib.shell.wrap name argv} $out/bin/${name}
          ''
        else
          ''
            printf '#!%s\nexec %s "$@"\n' \
              ${lib.escapeShellArg hlib.shell.sh} ${lib.escapeShellArg command} > $out/bin/${name}
            chmod +x $out/bin/${name}
          ''
      ) initCfg.shutdownCommands
    )
  );

  # the readiness tag as supportedFeatures.readiness names it; waitFor gets its sub-kind
  readinessKindName =
    variant:
    let
      kind = lib.head (lib.attrNames variant);
    in
    if kind == "waitFor" then "waitFor.${lib.head (lib.attrNames variant.waitFor)}" else kind;

  readinessNameOf = unit: readinessKindName unit.type.service.readiness;

  unsupportedReadiness =
    unit: unit.type ? service && !(lib.elem (readinessNameOf unit) cfg.supportedFeatures.readiness);

  # requires naming no unit: the unit would never start
  danglingEdges = lib.concatLists (
    lib.mapAttrsToList (
      name: unit: map (dep: "${name} -> ${dep}") (lib.filter (dep: !(cfg.units ? ${dep})) unit.requires)
    ) cfg.units
  );

  # cycle search. `path` is the current chain and catches back-edges. `visited` memoises
  # subtrees proven acyclic, so shared dependencies are walked once.
  detect =
    path: visited: name:
    if lib.elem name path then
      {
        cycle = path ++ [ name ];
        inherit visited;
      }
    else if visited ? ${name} then
      {
        cycle = null;
        inherit visited;
      }
    else
      let
        step = acc: dep: if acc.cycle != null then acc else detect (path ++ [ name ]) acc.visited dep;

        # skip dangling names; their own assertion reports them
        res = lib.foldl step {
          cycle = null;
          inherit visited;
        } (lib.filter (dep: cfg.units ? ${dep}) (cfg.units.${name}.requires or [ ]));
      in
      {
        inherit (res) cycle;
        # only once the whole subtree is clean
        visited = res.visited // {
          ${name} = true;
        };
      };

  # every unit is a potential root; `visited` carries over so the walk stays linear
  scan = lib.foldl (acc: name: if acc.cycle != null then acc else detect [ ] acc.visited name) {
    cycle = null;
    visited = { };
  } (lib.attrNames cfg.units);

  # The unit type. Readiness lists resolve to the first kind in `readinessKinds`, which the
  # implementation running these units supports.
  unitsTypeFor =
    readinessKinds:
    lib.types.attrsOf (
      lib.types.submodule (
        { name, config, ... }:
        {
          # HOME, USER and LOGNAME for units run as a user. Most backends' privilege-dropping
          # tools (chpst, setuidgid, run-as) set none of them.
          config.environment = lib.mkIf (config.user != null) (
            lib.mapAttrs (_: lib.mkDefault) {
              HOME = homeOf config.user;
              USER = config.user;
              LOGNAME = config.user;
            }
          );
          options = {
            enable = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = ''
                Whether this unit is part of the system.

                Units that require a disabled unit never start.
              '';
            };

            type = lib.mkOption {
              default = {
                service = { };
              };
              defaultText = lib.literalExpression "{ service = { }; }";
              example = lib.literalExpression ''{ service.readiness.pidfile.file = "/run/x.pid"; }'';
              description = ''
                The kind of unit, and its settings.

                - `service`: a long-running process.
                - `oneshot`: a command that is ready once it exits successfully.
                - `shutdown`: a command run once at shutdown, after everything else stopped.
              '';
              type =
                let
                  command = lib.mkOption {
                    type = program;
                    description = ''
                      The command this unit runs.
                    '';
                  };

                  # ---- lifecycle: options for the kinds that run a process ----

                  terminal = lib.mkOption {
                    type = lib.types.bool;
                    default = false;
                    description = ''
                      Whether this unit's command opens a terminal itself and makes it its
                      standard input, output and error - a getty, or a greeter run through one.
                      The implementation then does not capture its output.
                    '';
                  };

                  restartIfChanged = lib.mkOption {
                    type = lib.types.bool;
                    default = true;
                    description = ''
                      Whether a switch may stop and start this unit when its definition has
                      changed.

                      Set to `false` for units whose restart would end user sessions, such as a
                      display manager. The change then applies the next time the unit starts.
                      New units are still started and removed ones still stopped.
                    '';
                  };

                  reloadTriggers = lib.mkOption {
                    type = with lib.types; listOf (either path str);
                    default = [ ];
                    example = lib.literalExpression "[ config.services.foo.configFile ]";
                    description = ''
                      Files the unit reads but does not name in its command, such as a
                      configuration file at a fixed path. A change to one counts as a change to
                      the unit.

                      A changed unit is reloaded if it sets {option}`type.service.reload`, and
                      restarted otherwise.
                    '';
                  };

                  startTimeout = lib.mkOption {
                    type = with lib.types; nullOr ints.unsigned;
                    default = null;
                    description = ''
                      Seconds this unit may take to become ready before it is considered
                      failed. `null` means no limit, on every implementation.

                      For a service, subject to
                      {option}`providers.services.supportedFeatures.startTimeout`. A oneshot's
                      command is run under `timeout`, so it holds on every implementation.
                    '';
                  };

                  stopTimeout = lib.mkOption {
                    type = with lib.types; nullOr ints.unsigned;
                    default = null;
                    description = ''
                      Seconds this unit is given to exit after being asked to stop, before it
                      is killed. Subject to
                      {option}`providers.services.supportedFeatures.stopTimeout`.

                      Implementation defaults are a few seconds. Set this for units that flush
                      state on exit, such as databases.
                    '';
                  };

                  # bounds a oneshot with `timeout`, which works on every implementation
                  oneshotCommand =
                    oneshot:
                    if oneshot.startTimeout == null then
                      oneshot.command
                    else
                      "${lib.getExe' pkgs.busybox "timeout"} ${toString oneshot.startTimeout} ${oneshot.command}";

                  waitFor = lib.mkOption {
                    description = ''
                      Ready once something appears, for a daemon with no readiness protocol.
                      Implementations use a native mechanism where they have one and poll
                      otherwise.
                    '';

                    type = lib.types.attrTag {
                      socket = lib.mkOption {
                        description = ''
                          Ready once connecting to the socket succeeds, not merely once the
                          path exists.
                        '';
                        type = lib.types.submodule {
                          options.path = lib.mkOption {
                            type = lib.types.str;
                            example = "/run/dbus/system_bus_socket";
                            description = "The socket this unit binds.";
                          };
                        };
                      };

                      pidfile = lib.mkOption {
                        description = ''
                          Ready once the file exists and the process it names is alive.

                          Only for daemons that fork into the background. A program that
                          stays in the foreground and writes a pid file wants `path`.
                        '';
                        type = lib.types.submodule {
                          options.file = lib.mkOption {
                            type = lib.types.str;
                            example = "/run/nginx.pid";
                            description = "The file the daemon writes its process ID to.";
                          };
                        };
                      };

                      path = lib.mkOption {
                        description = ''
                          Ready once the path exists.
                        '';
                        type = lib.types.submodule {
                          options.path = lib.mkOption {
                            type = lib.types.str;
                            example = "/run/something.ready";
                            description = "The path to wait for.";
                          };
                        };
                      };

                      check = lib.mkOption {
                        description = ''
                          Ready once this command exits successfully. It runs once and does
                          its own waiting, e.g. until a database accepts queries.

                          A command that never returns blocks dependants until
                          {option}`startTimeout`, where supported.
                        '';
                        type = lib.types.submodule {
                          options.command = lib.mkOption {
                            type = program;
                            example = lib.literalExpression ''
                              hlib.shell.write "pg-ready" '''
                                until pg_isready -q; do sleep 0.1; done
                              '''
                            '';
                            description = "The command whose successful exit means ready.";
                          };
                        };
                      };
                    };
                  };

                  reload = lib.mkOption {
                    type = with lib.types; nullOr program;
                    default = null;
                    example = lib.literalExpression ''"''${pkgs.keyd}/bin/keyd reload"'';
                    description = ''
                      Command that makes this daemon re-read its configuration. Run directly,
                      not through the supervisor.

                      When set, a switch reloads a changed unit instead of restarting it.
                      `null` means the unit is restarted.
                    '';
                  };

                  readiness = lib.mkOption {
                    default = [ { fork = { }; } ];
                    defaultText = lib.literalExpression ''[ "fork" ]'';

                    # picks the first kind the implementation supports
                    apply =
                      value:
                      let
                        list = if lib.isList value then value else [ value ];
                        supported = variant: lib.elem (readinessKindName variant) readinessKinds;
                      in
                      # no match: return the last, so the assertion can name it
                      if lib.any supported list then lib.findFirst supported null list else lib.last list;
                    description = ''
                      How this unit signals it is ready. A list is tried in order, and the
                      first kind the implementation supports is used. End it with `fork` to
                      always resolve.

                      - `notify`, `s6`: the daemon reports readiness itself.
                      - `waitFor`: the supervisor waits for a socket, pid file, path or check.
                      - `fork`: ready as soon as the process starts.
                    '';
                    type =
                      let
                        kind = lib.types.coercedTo lib.types.str (k: { ${k} = { }; }) (
                          lib.types.attrTag {
                            fork = lib.mkOption {
                              type = lib.types.submodule { };
                              description = "Ready as soon as it has been forked.";
                            };
                            notify = lib.mkOption {
                              type = lib.types.submodule { };
                              description = "Ready on an sd_notify-style READY=1.";
                            };
                            s6 = lib.mkOption {
                              description = ''
                                Ready on an s6-style notification: a newline written to a
                                descriptor the supervisor provides.
                              '';
                              type = lib.types.submodule {
                                options.flag = lib.mkOption {
                                  type = with lib.types; nullOr str;
                                  default = null;
                                  example = "-D";
                                  description = ''
                                    The daemon's option for the notification descriptor. The
                                    implementation appends it with the descriptor it chose.

                                    `null` if the daemon takes the descriptor another way.
                                  '';
                                };
                              };
                            };

                            inherit waitFor;
                          }
                        );
                      in
                      # `either`, not coercedTo, which cannot take submodule types
                      lib.types.either kind (lib.types.listOf kind);
                  };
                in
                lib.types.coercedTo lib.types.str (kind: { ${kind} = { }; }) (
                  lib.types.attrTag {
                    service = lib.mkOption {
                      description = "A long-running process.";
                      type = lib.types.submodule {
                        options = {
                          inherit
                            command
                            readiness
                            reload
                            terminal
                            restartIfChanged
                            reloadTriggers
                            startTimeout
                            stopTimeout
                            ;
                        };
                      };
                    };

                    oneshot = lib.mkOption {
                      description = ''
                        A command that is ready once it exits successfully.

                        To wait for something to appear, use a command from
                        {option}`providers.services.lib.waitFor`.
                      '';
                      apply = oneshot: oneshot // { command = oneshotCommand oneshot; };
                      type = lib.types.submodule {
                        options = {
                          inherit
                            command
                            terminal
                            restartIfChanged
                            reloadTriggers
                            startTimeout
                            ;
                        };
                      };
                    };

                    shutdown = lib.mkOption {
                      description = ''
                        A command run once at shutdown, after every other unit has stopped.

                        Shutdown units run as one script, ordered by {option}`requires`, which
                        may name only other shutdown units.
                      '';
                      type = lib.types.submodule {
                        options = { inherit command; };
                      };
                    };
                  }
                );
            };

            description = lib.mkOption {
              type = lib.types.str;
              description = ''
                A short human-readable description of this unit.
              '';
            };

            log = lib.mkOption {
              type = lib.types.bool;
              default = !(config.type.service.terminal or false) && name != "syslogd";
              defaultText = lib.literalMD "`true`, except for terminal units and `syslogd`";
              description = ''
                Whether this unit's output goes to {option}`providers.services.log.command`.
                Otherwise it goes wherever the service manager sends it, usually the console.
              '';
            };

            requires = lib.mkOption {
              type = with lib.types; listOf str;
              default = [ ];
              description = ''
                Units that must be ready before this one starts. Nothing is implied.

                Common choices: `tmpfiles-setup` for state directories, `syslogd` for logging,
                {option}`providers.devices.lib` for devices. Wrap units only some machines have
                in {option}`providers.services.lib.present`.

                For a `shutdown` unit, only other shutdown units.
              '';
            };

            user = lib.mkOption {
              type = with lib.types; nullOr str;
              default = null;
              description = ''
                The user this unit runs as.
              '';
            };

            group = lib.mkOption {
              type = with lib.types; nullOr str;
              default = null;
              description = ''
                The group this unit runs as. With {option}`user` set and this null, the user's
                primary group.
              '';
            };

            environment = lib.mkOption {
              type = with lib.types; attrsOf str;
              default = { };
              example = {
                TZ = "CET";
              };
              description = ''
                Environment variables passed to this unit's process.
              '';
            };

            path = lib.mkOption {
              type = with lib.types; listOf (either package str);
              default = [ ];
              description = ''
                Packages and directories placed on this unit's `PATH`. Units start with a bare
                environment.
              '';
            };

            cgroup = {
              enable = lib.mkOption {
                type = lib.types.bool;
                default = true;
                description = ''
                  Whether this unit runs in its own cgroup. When it stops, every process left
                  in it is killed. Subject to
                  {option}`providers.services.supportedFeatures.cgroups`.
                '';
              };

              parent = lib.mkOption {
                type = lib.types.str;
                default = "system";
                example = "maint";
                description = ''
                  The group from {option}`providers.services.cgroups` this unit's cgroup is
                  made in, as `<parent>/<unit>`. A user's units go in their session's cgroup
                  instead, as `<session>/delegated/<unit>`, except under systemd, whose user
                  manager places them.
                '';
              };

              settings = lib.mkOption {
                type = with lib.types; attrsOf (either str int);
                default = { };
                example = {
                  "memory.max" = "1G";
                  "cpu.weight" = 50;
                };
                description = ''
                  cgroup v2 files written in this unit's cgroup before it starts.
                '';
              };

              delegate = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = ''
                  Whether this unit's user may manage the cgroup's subtree, for units that make
                  cgroups of their own, such as a container runtime.
                '';
              };
            };
          };

          config = {
            description = lib.mkDefault name;
          };
        }
      )
    );

  # what a backend can do. Each one says what its init does itself (`features.native`) and
  # what harmonix's wrappers add (`features.emulated`); `emulate` chooses which wrappers to use.
  readinessKinds = [
    "fork"
    "notify"
    "s6"
    "waitFor.socket"
    "waitFor.pidfile"
    "waitFor.path"
    "waitFor.check"
  ];

  featureDescriptions = {
    startTimeout = ''
      bound how long a unit may take to become ready before it is considered failed. Without
      it, a unit which never becomes ready stalls every unit which requires it, directly or
      transitively, for the remainder of the boot
    '';
    stopTimeout = "bound how long a unit may take to stop before it is killed outright";
    readiness = ''
      observe these readiness kinds, named as they are tagged in
      {option}`providers.services.units.<name>.type`. A unit asking for any other kind is refused
      at evaluation
    '';
    user = "run a unit as a given user";
    group = "run a unit under a given group";
    path = ''
      give a unit its own `PATH`. Without it, a unit's command must name everything it runs
      absolutely
    '';
    cgroups = ''
      run each unit in its own cgroup, as {option}`providers.services.units.<name>.cgroup`
      describes, and stop everything it started when it stops
    '';
  };

  # one option per feature; `defaults` gives each a default, or omits it to require one
  featureOptions =
    what: defaults:
    lib.mapAttrs (
      name: description:
      lib.mkOption (
        {
          type =
            if name == "readiness" then lib.types.listOf (lib.types.enum readinessKinds) else lib.types.bool;
          description = "Whether ${what} can ${description}.";
        }
        // lib.optionalAttrs (defaults ? ${name}) { default = defaults.${name}; }
      )
    ) featureDescriptions;

  # native, plus what is emulated and switched on
  supportedOf =
    native: emulated: name:
    if name == "readiness" then
      lib.unique (native.readiness ++ lib.optionals cfg.emulate.readiness emulated.readiness)
    else
      native.${name} || (cfg.emulate.${name} && emulated.${name});
in
{
  imports = [
    ./graph.nix
    ./mounts.nix
    ./ctl.nix
    ./switch.nix
    ./tmpfiles.nix
    ./users.nix
    (import ./initrd.nix { inherit unitsTypeFor; })
    ./initrd-host.nix
  ];

  options.providers.services = {
    features = {
      native = featureOptions "the selected implementation's init, on its own," { };

      emulated =
        featureOptions "harmonix's wrappers, where {option}`providers.services.emulate` allows,"
          (lib.mapAttrs (name: _: if name == "readiness" then [ ] else false) featureDescriptions);
    };

    emulate = lib.mapAttrs (
      name: _:
      lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Whether to use harmonix's emulation of `${name}` where the selected implementation
          lacks it natively. See {option}`providers.services.features.emulated`.
        '';
      }
    ) featureDescriptions;

    supportedFeatures = lib.mapAttrs (
      name: _:
      lib.mkOption {
        type =
          if name == "readiness" then lib.types.listOf (lib.types.enum readinessKinds) else lib.types.bool;
        readOnly = true;
        default = supportedOf cfg.features.native cfg.features.emulated name;
        defaultText = lib.literalMD "native, plus what is emulated and switched on";
        description = ''
          Whether the selected {option}`providers.services` implementation can ${featureDescriptions.${name}},
          natively or through emulation.
        '';
      }
    ) featureDescriptions;

    backend = lib.mkOption {
      type = lib.types.enum [ "none" ];
      default = "none";
      description = ''
        The selected module which should implement functionality for the {option}`providers.services` contract.

        PID 1 is chosen separately, with {option}`providers.init.backend`.

        Each implementation sets this from its own `enable`, e.g. `dinit.enable = true`.
        Enabling two is a conflict.
      '';
    };
    initPaths =
      let
        mount = lib.types.submodule {
          options = {
            device = lib.mkOption {
              type = lib.types.str;
              description = "Mount source. Shown in `findmnt`; ignored by pseudo-filesystems.";
            };

            fsType = lib.mkOption {
              type = lib.types.str;
              description = "The filesystem type, as the kernel names it.";
            };

            options = lib.mkOption {
              type = with lib.types; listOf str;
              default = [ ];
              description = "Mount options.";
            };
          };
        };

        directory = lib.types.submodule { };

        symlink = lib.types.submodule {
          options.target = lib.mkOption {
            type = lib.types.str;
            description = "What the link points at. An existing link is replaced.";
          };
        };

        fifo = lib.types.submodule {
          options.mode = lib.mkOption {
            type = lib.types.int;
            description = "The pipe's permissions, as a number: `384` is 0600.";
          };
        };

        copy = lib.types.submodule {
          options = {
            from = lib.mkOption {
              type = lib.types.path;
              description = "Tree to copy. Symlinks are followed.";
            };

            writable = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Whether the copy is made writable by its owner.";
            };
          };
        };
      in
      lib.mkOption {
        internal = true;

        type = lib.types.attrsOf (
          lib.types.nullOr (
            lib.types.attrTag {
              mount = lib.mkOption {
                type = mount;
                description = "A filesystem, mounted before activation.";
              };
              directory = lib.mkOption {
                type = directory;
                description = "A directory, created after activation.";
              };
              symlink = lib.mkOption {
                type = symlink;
                description = "A symbolic link, made after activation.";
              };
              fifo = lib.mkOption {
                type = fifo;
                description = "A named pipe, made after activation.";
              };
              copy = lib.mkOption {
                type = copy;
                description = "A copy of a tree, replacing whatever is there, made after activation.";
              };
            }
          )
        );

        default = { };

        description = ''
          Paths `harmonix-init` puts in place before exec'ing the init, keyed by path. `mount`
          entries are made before activation, the rest after it. Each kind is ordered
          shallowest first.

          - an entry is a request: `initPaths."/dev/pts".mount = { ... };`
          - `null` claims the path for the init itself: `initPaths."/dev/pts" = null;`
          - every path in `baselineInitPaths` must be one or the other.

          `/proc` is mounted by `harmonix-init` itself and is not listed.
        '';
      };

    baselineInitPaths = lib.mkOption {
      type = with lib.types; listOf str;
      internal = true;
      readOnly = true;

      default = [
        "/sys"
        "/sys/fs/cgroup"
        "/dev"
        "/dev/pts"
        "/dev/shm"
        "/dev/mqueue"
        "/run"
      ];

      description = ''
        The filesystems a Linux userland expects before it starts. Each must be in
        {option}`providers.services.initPaths` - asked of `harmonix-init`, or claimed with `null`
        by an init that mounts it itself.
      '';
    };

    log = {
      command = lib.mkOption {
        type = with lib.types; nullOr (listOf str);
        default = null;
        example = [
          "s6-log"
          "T"
          "/var/log/%n"
        ];
        description = ''
          The program a unit's output is piped to, as an argv. `%n` is replaced with the unit's
          name. It reads stdout and stderr, merged, on its standard input.

          `null` leaves output where the service manager sends it, usually the console. A unit
          opts out with {option}`providers.services.units.<name>.log`.
        '';
      };

      commands = lib.mkOption {
        type = with lib.types; attrsOf (nullOr (listOf str));
        readOnly = true;
        internal = true;
        default = lib.mapAttrs (
          name: unit:
          if unit.log && cfg.log.command != null then
            map (lib.replaceStrings [ "%n" ] [ name ]) cfg.log.command
          else
            null
        ) cfg.units;
        description = "Each unit's logger argv, or null. For implementations.";
      };
    };

    # What the service manager offers PID 1. `providers.init` picks one.
    pid1 = {
      exec = lib.mkOption {
        type = with lib.types; nullOr (listOf str);
        default = null;
        internal = true;
        description = ''
          The argv to run the service manager as PID 1, or null if it cannot be PID 1. Used
          when {option}`providers.init.backend` is `self`.
        '';
      };

      shutdownCommands = lib.mkOption {
        type = lib.types.attrsOf program;
        default = { };
        internal = true;
        description = ''
          With {option}`providers.services.pid1.exec`: the commands that ask it to `poweroff`,
          `reboot` and `halt`.
        '';
      };

      hosted = lib.mkOption {
        type = lib.types.nullOr (
          lib.types.submodule {
            options = {
              child = lib.mkOption {
                type = lib.types.str;
                description = "The command PID 1 runs as its child. Must not exit.";
              };

              stop = lib.mkOption {
                type = lib.types.str;
                description = ''
                  The command PID 1 runs on the way down: it stops every unit, runs the shutdown
                  units, and returns. PID 1 then reboots or powers off.
                '';
              };
            };
          }
        );
        default = null;
        internal = true;
        description = ''
          How to run the service manager under another PID 1, or null if it cannot be.
        '';
      };
    };

    initConfig = lib.mkOption {
      type = with lib.types; nullOr path;
      default = null;
      internal = true;

      description = ''
        {option}`providers.init.exec` and the early filesystems, as `harmonix-init.json` in the
        toplevel.
      '';
    };

    lib = lib.mkOption {
      readOnly = true;
      type = lib.types.raw;
      default = {
        inherit (hlib.readiness) waitFor;

        inherit (hlib.units) present;
      };
      defaultText = lib.literalMD "functions; see the description";
      example = lib.literalExpression ''
        {
          # a daemon which keeps state, logs, and touches hardware
          providers.services.units.foo.requires = [
            "tmpfiles-setup"
          ]
          ++ config.providers.services.lib.present [ "syslogd" ]
          ++ config.providers.devices.lib.upTo "settled";

          # a gate: dependants of `dev-ttyUSB0` start once the device node is there
          providers.services.units.dev-ttyUSB0 = {
            type.oneshot = {
              command = config.providers.services.lib.waitFor.path "/dev/ttyUSB0";
              startTimeout = 60;
            };
          };
        }
      '';
      description = ''
        Functions for writing units.

        `present names`: the names in `names` that are enabled units on this machine. Use it
        for units only some machines have, such as `syslogd`.

        `waitFor.path`, `waitFor.socket`, `waitFor.pidfile`: take a path and return a command
        that blocks until it exists. `waitFor.bus` takes a D-Bus name and blocks until it has
        an owner on the system bus; use it as `readiness.waitFor.check.command` for a daemon
        reached over D-Bus. As a oneshot's command they make a gate other units can
        require. Bound the wait with the oneshot's `startTimeout`.
      '';
    };

    cgroups = lib.mkOption {
      type = with lib.types; attrsOf (attrsOf (either str int));
      default = { };
      example = {
        system."cpu.weight" = 9700;
        maint."cpu.weight" = 100;
      };
      description = ''
        Top-level cgroups, by name, with the cgroup v2 files written in each. `system`, for
        system units, and `user`, for users' sessions, always exist. Subject to
        {option}`providers.services.supportedFeatures.cgroups`.

        Sessions are made in `user`, by sessiond or, with no session manager, at login. elogind
        puts each session in a top-level cgroup of its own, and `user`'s files are written in
        each. A session's processes run in `<session>/session`, and its user's units in
        `<session>/delegated`, which the user owns.
      '';
    };

    units = lib.mkOption {
      default = { };
      description = ''
        The system's service graph.

        A unit starts once every unit it requires is ready. A unit that requires nothing starts
        at boot.

        Dependencies govern starting. A running unit keeps running if a unit it requires stops
        or restarts, except on s6-rc, which restarts it too. Units are stopped only by shutdown or
        reconfiguration.
      '';
      type = unitsTypeFor cfg.supportedFeatures.readiness;
    };

  };

  config = {
    # with an argv, the kernel runs harmonix-init, which execs the backend
    boot.init =
      if initCfg.exec != null then
        lib.getExe harmonixInit
      else
        throw "providers.init.backend is `${initCfg.backend}`, which gives harmonix-init nothing to exec.";

    providers.services.cgroups = {
      system = { };
      user = { };
    };

    # an init with cgroups of its own makes its groups itself
    system.activation.scripts.cgroups = lib.mkIf (
      cfg.supportedFeatures.cgroups && !cfg.features.native.cgroups
    ) hlib.emulation.cgroupSetup;

    # what harmonix-init itself needs. mkDefault per entry, not the option default, so a backend
    # can override one entry without replacing the set.
    providers.services.initPaths = lib.mapAttrs (_: lib.mkDefault) (
      lib.getAttrs [ "/sys" "/dev" "/run" ] hlib.backends.initPaths
    );

    # separate from boot.json, which is the bootspec's
    providers.services.initConfig = lib.mkIf (initCfg.exec != null) (
      pkgs.writeText "harmonix-init.json" (
        builtins.toJSON {
          version = 1;
          inherit (initCfg) exec;

          # non-mount initPaths, run after activation, shallowest first
          pre =
            let
              op =
                e:
                {
                  directory = {
                    op = "mkdir";
                    inherit (e) path;
                  };
                  symlink = {
                    op = "symlink";
                    from = e.value.target;
                    to = e.path;
                  };
                  fifo = {
                    op = "mkfifo";
                    inherit (e) path;
                    inherit (e.value) mode;
                  };
                  copy = {
                    op = "copyTree";
                    from = "${e.value.from}";
                    to = e.path;
                    inherit (e.value) writable;
                  };
                }
                .${e.kind};
            in
            map op (byDepth (e: e.path) (lib.filter (e: e.kind != "mount") requestedInitPaths));

          # `/`: a tmpfs for harmonix-init to set up, or the flags the kernel could not apply. null,
          # not `{ }`, when undeclared: `{ }` fails to parse.
          root =
            let
              r = config.fileSystems."/" or null;
            in
            if r != null then { inherit (r) fsType options; } else null;

          # virtual filesystems, then neededForBoot ones (except `/`), each shallowest first
          mounts =
            let
              early = lib.filter (fs: fs.neededForBoot && fs.mountPoint != "/") (
                lib.attrValues config.fileSystems
              );

              virtual = map (e: e.value // { mountPoint = e.path; }) (
                lib.filter (e: e.kind == "mount") requestedInitPaths
              );

              shallowestFirst = byDepth (fs: fs.mountPoint);

              named = map (fs: {
                inherit (fs)
                  device
                  mountPoint
                  fsType
                  options
                  ;
              });
            in
            named (shallowestFirst virtual) ++ named (shallowestFirst early);
        }
      )
    );

    # A different init or service manager needs a reboot. Compare backend names: the executables
    # change on every rebuild.
    system.switch.inhibitors.init =
      if initCfg.backend == "self" then cfg.backend else "${initCfg.backend}/${cfg.backend}";

    # poweroff/reboot/halt for the selected backend. hiPrio wins over other inits' binaries
    # of the same name.
    environment.systemPackages = [
      (lib.hiPrio shutdownPackage)
    ]
    # what PAM runs at login (hlib.services.pamCgroupSession), for logins that do not go
    # through PAM: `harmonix-session-cgroup <user> <command>...`, as root
    ++ lib.optional hlib.emulation.sessionCgroups (
      pkgs.runCommand "harmonix-session-cgroup" { } ''
        mkdir -p $out/bin
        ln -s ${hlib.emulation.sessionCgroup} $out/bin/harmonix-session-cgroup
      ''
    );

    warnings =
      lib.optionals (cfg.units != { } && cfg.backend == "none") [
        ''
          no services provider backend has been enabled, yet the following units are defined:
          ${lib.concatStringsSep ", " (lib.attrNames cfg.units)}
          select a backend implementation to use these units
        ''
      ]
      # unsupported capabilities warn: the unit still works, without the guarantee.
      # Unsupported readiness is refused instead, in the assertions.
      ++ lib.optionals (cfg.backend != "none" && !cfg.supportedFeatures.startTimeout) (
        lib.mapAttrsToList (
          name: _:
          "providers.services.units.${name} sets a startTimeout, which the ${cfg.backend} "
          + "implementation cannot bound - a unit which never becomes ready will stall "
          + "everything requiring it."
          # services only: oneshots are bounded by `timeout`
        ) (lib.filterAttrs (_: u: (serviceOf u).startTimeout or null != null) cfg.units)
      )
      ++ lib.optionals (cfg.backend != "none" && !cfg.supportedFeatures.stopTimeout) (
        lib.mapAttrsToList (
          name: _:
          "providers.services.units.${name} sets a stopTimeout, which the ${cfg.backend} "
          + "implementation cannot bound - it will be killed on whatever schedule that "
          + "implementation uses."
        ) (lib.filterAttrs (_: u: (serviceOf u).stopTimeout or null != null) cfg.units)
      )
      # an unsupported `user` means the unit runs as root
      ++ lib.optionals (cfg.backend != "none") (
        lib.optionals (!cfg.supportedFeatures.user) (
          lib.mapAttrsToList (
            name: unit:
            "providers.services.units.${name} is to run as ${unit.user}, which the ${cfg.backend} "
            + "implementation cannot arrange - it will run as root instead."
          ) (lib.filterAttrs (_: u: u.user != null) cfg.units)
        )
        ++ lib.optionals (!cfg.supportedFeatures.group) (
          lib.mapAttrsToList (
            name: unit:
            "providers.services.units.${name} is to run under the group ${unit.group}, which the "
            + "${cfg.backend} implementation cannot arrange."
          ) (lib.filterAttrs (_: u: u.group != null) cfg.units)
        )
        ++ lib.optionals (!cfg.supportedFeatures.path) (
          lib.mapAttrsToList (
            name: _:
            "providers.services.units.${name} sets a path, which the ${cfg.backend} "
            + "implementation cannot give it - its command must name what it runs absolutely."
          ) (lib.filterAttrs (_: u: u.path != [ ]) cfg.units)
        )
      );

    assertions = [
      (
        let
          strays = lib.filterAttrs (_: u: u.cgroup.enable && !(cfg.cgroups ? ${u.cgroup.parent})) cfg.units;
        in
        {
          assertion = !cfg.supportedFeatures.cgroups || strays == { };
          message = ''
            providers.services units name a cgroup parent missing from providers.services.cgroups:
            ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: u: "${name} -> ${u.cgroup.parent}") strays)}
          '';
        }
      )

      {
        assertion = danglingEdges == [ ];
        message = ''
          providers.services units require units which are not defined:
          ${lib.concatStringsSep "\n" danglingEdges}
        '';
      }

      {
        assertion = scan.cycle == null;
        message = ''
          providers.services units form a dependency cycle, so none of them could ever start:
          ${lib.concatStringsSep " -> " (scan.cycle or [ ])}
        '';
      }

      # every baseline path must be requested or claimed
      (
        let
          unsaid = lib.filter (p: !(cfg.initPaths ? ${p})) cfg.baselineInitPaths;
        in
        {
          assertion = initCfg.exec == null || unsaid == [ ];
          message = ''
            providers.services backend `${cfg.backend}` with providers.init backend `${initCfg.backend}` says
            nothing about ${lib.concatStringsSep ", " unsaid}.

            Each of these is expected before userspace starts, so each has to be in
            `providers.services.initPaths`: asked of harmonix-init, from
            lib/init-paths.nix, or set to `null` if the init mounts it
            itself.
          '';
        }
      )
    ]

    # no edges between shutdown units and the rest
    ++ lib.mapAttrsToList (
      name: unit:
      let
        mine = hlib.shutdown.isShutdown unit;
        crossing = lib.filter (
          dep: cfg.units ? ${dep} && hlib.shutdown.isShutdown cfg.units.${dep} != mine
        ) unit.requires;
      in
      {
        assertion = crossing == [ ];
        message =
          if mine then
            ''
              providers.services.units.${name} is a shutdown unit, and requires units which are
              not: ${lib.concatStringsSep ", " crossing}

              A shutdown unit runs after every other unit has stopped, so its `requires` order
              it among the other shutdown units and can name nothing else.
            ''
          else
            ''
              providers.services.units.${name} requires shutdown units, which only run on the
              way down: ${lib.concatStringsSep ", " crossing}
            '';
      }
    ) cfg.units

    # unsupported readiness is refused: dependants would start too early, or a forking daemon
    # would be restarted forever
    ++ lib.optionals (cfg.backend != "none") (
      lib.mapAttrsToList (name: unit: {
        assertion = false;
        message = ''
          providers.services.units.${name} reports readiness by ${readinessNameOf unit}, which
          the ${cfg.backend} implementation cannot observe.

          It observes: ${lib.concatStringsSep ", " cfg.supportedFeatures.readiness}
        ''
        + lib.optionalString (lib.elem (readinessNameOf unit) cfg.features.emulated.readiness) ''

          harmonix can emulate it: set providers.services.emulate.readiness = true.
        '';
      }) (lib.filterAttrs (_: unsupportedReadiness) cfg.units)
    );
  };
}
