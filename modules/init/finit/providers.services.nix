{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.providers.services;

  # finit checks, mounts and swaps on everything in its fstab before the first service starts.
  # The mount-filesystems and swap units do that work for /etc/fstab, so finit gets an empty one.
  finit = import ./package.nix {
    inherit config pkgs lib;
    fstab = pkgs.writeText "finit-fstab" "";
  };

  render = import ./format.nix { inherit pkgs lib; };

  stanzas =
    import ./tree.nix
      {
        inherit pkgs lib hlib;
        true' = lib.getExe' config.programs.coreutils.package "true";
      }
      {
        inherit (cfg) units;
        fingerprintOf = name: cfg.switch.fingerprints.${name};
        logCommands = cfg.log.commands;
        primaryGroupOf = user: config.users.users.${user}.group or null;
      };

  inherit (stanzas)
    bootSide
    companionOf
    conditionOf
    kindOf
    ;

  # All shutdown units run as one script: finit does not reliably run a sequence of stanzas at
  # shutdown (tests/providers/services.nix).
  shutdownScript = hlib.shutdown.scriptFor cfg;

  # finit.conf: what every stanza starts with
  settings = {
    readiness = "none";

    # the top-level groups, beside finit's own init, system and user
    cgroup = cfg.cgroups;
    runlevel = 2;
    # finit exports the fstab it read as FSTAB_FILE, which fsck honours
    environment.FSTAB_FILE = "/etc/fstab";
    environment.PATH = lib.makeBinPath [
      config.programs.coreutils.package
      pkgs.findutils
      pkgs.gnugrep
      pkgs.gnused
      finit

      # required by finit on shutdown
      pkgs.util-linux.mount

      # for finit log rotation
      pkgs.gzip
    ];
  };

  # Ctrl-Alt-Del: finit turns SIGINT into the `sys/key/ctrlaltdel` condition. Other backends
  # do not handle it yet.
  ctrlAltDel = {
    description = "rebooting system";
    runlevel = "12345789";
    conditions = [ "sys/key/ctrlaltdel" ];
    command = "${finit}/bin/initctl reboot";
  };
in
{
  options.providers.services = {
    backend = lib.mkOption {
      type = lib.types.enum [ "finit" ];
    };
  };

  config = lib.mkMerge [
    (lib.mkIf (cfg.backend == "finit") {
      # Activation also runs in finit's harmonix-setup plugin, so it runs twice here. It is
      # idempotent; the plugin is to be removed.
      providers.services.pid1.exec = [ "${finit}/bin/finit" ];

      system.switch.inhibitors.finit-format = "libconfuse";

      # finit mounts /sys/fs/cgroup (it manages cgroups), /dev/pts and /dev/shm itself. Its
      # /dev/mqueue is a tmpfs, not mqueue, so harmonix-init mounts the real one first.
      providers.services.initPaths = {
        "/sys/fs/cgroup" = null;
        "/dev/pts" = null;
        "/dev/shm" = null;
      }
      // lib.getAttrs [ "/dev/mqueue" ] hlib.backends.initPaths;

      providers.services.pid1.shutdownCommands = {
        poweroff = "${finit}/bin/poweroff";
        reboot = "${finit}/bin/reboot";
        halt = "${finit}/bin/halt";
      };

      providers.services.features.native = {
        # finit can bound stopping (`kill`) but not starting
        startTimeout = false;
        stopTimeout = true;

        # all of them: notify and s6 natively, pidfile through `pidfile`, the rest through the
        # companion task
        readiness = [
          "fork"
          "notify"
          "s6"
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

      # No user scope: finit has no per-user mode yet (as non-root, non-PID-1 it exits
      # EX_NOPERM).

      environment.systemPackages = [ finit ];

      # `initctl enable` links stanzas here
      providers.services.tmpfiles.rules = [
        {
          path = "/etc/finit.d/enabled";
          type.directory.mode = "0755";
        }
      ];

      environment.etc =
        lib.mapAttrs
          (_: source: {
            inherit source;
            # a direct symlink, so activation does not make finit reload every stanza
            mode = "direct-symlink";
          })
          (
            {
              "finit.conf" = render.conf settings;
            }
            // render.files {
              inherit (stanzas) services;
              basePath = settings.environment.PATH;
              tasks = stanzas.tasks // {
                ctrl-alt-del = ctrlAltDel;
              };
            }
          )
        // lib.optionalAttrs (shutdownScript != null) {
          # The shutdown script as a HOOK_SHUTDOWN hook, which finit waits for. A `run` stanza
          # is not ordered against the power-off and can be skipped.
          "finit/hook/sys/shutdown/providers-services-shutdown".source = shutdownScript;
        };

      # A unit is up if its companion's condition file exists in /run/finit/cond. Oneshots that
      # are up report `done`.
      providers.services.ctl.status = toString (
        pkgs.writeShellScript "finit-status" (
          lib.concatStrings (
            lib.mapAttrsToList (name: unit: ''
              if [ -e /run/finit/cond/${conditionOf name} ]; then
                printf '%s\t%s\n' ${lib.escapeShellArg name} ${
                  if kindOf unit == "oneshot" then "done" else "running"
                }
              else
                printf '%s\tstopped\n' ${lib.escapeShellArg name}
              fi
            '') bootSide
          )
        )
      );

      # `initctl reload` reconciles finit with /etc/finit.d by itself
      # (tests/finit/remain-after-exit.nix). So `list` reports nothing and both operations reload.
      providers.services.switch = {
        list = pkgs.writeShellScript "finit-list" ":";

        activate = pkgs.writeShellScript "finit-reload" ''
          ${lib.getExe' finit "initctl"} reload
        '';

        deactivate = pkgs.writeShellScript "finit-reload" ''
          ${lib.getExe' finit "initctl"} reload
        '';
      };

      assertions = lib.mapAttrsToList (name: _: {
        assertion = !(cfg.units ? ${companionOf name});
        message = ''
          providers.services.units.${companionOf name} collides with the companion task the finit
          backend emits for providers.services.units.${name}. Rename one of them.
        '';
      }) bootSide;
    })
  ];
}
