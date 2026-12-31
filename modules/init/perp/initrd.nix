# perp in the initrd, under harmonix-initrd: perpd over service directories built from the
# initrd's units.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.providers.services.initrd;
  inherit (import ./tree.nix { inherit pkgs lib hlib; }) bin treeFor;

  # not the system's: /run moves along to it
  base = "/run/initrd-perp/service";
  control = "/run/initrd-perp/control";
  latchDir = "/run/initrd-perp/latch";

  # rc.main latches a oneshot on success only
  units = hlib.backends.initrdUnits {
    inherit (cfg) failureCommand;
  } cfg.units;

  initrd = treeFor {
    label = "initrd";
    inherit
      base
      control
      latchDir
      units
      ;
    logCommands = cfg.log.commands;
    fingerprintOf = name: name;
  };

  # The scripts the tree links to, as a text file contentsOf follows: it does not look inside
  # directories.
  references = pkgs.runCommand "perp-initrd-references" { } ''
    find ${initrd.tree} -type l -exec readlink {} + | sort -u > $out
  '';

  # copied, since perp marks a service active with its directory's sticky bit
  child = pkgs.writeScript "perp-initrd" (
    ''
      #!/bin/sh
      PATH=/bin:/sbin
      export PATH
      mkdir -p ${dirOf base} ${control}
      cp -rL ${initrd.tree} ${base}
      chmod -R u+w ${base}
    ''
    + initrd.startPerpd
  );

  # perpd stops every service, then exits; give up after 10s
  stop = pkgs.writeScript "perp-initrd-stop" ''
    #!/bin/sh
    pid=$(tr -cd '0-9' < ${control}/perpd.pid 2>/dev/null)
    if [ -n "$pid" ] && kill -TERM "$pid" 2>/dev/null; then
      i=0
      while [ $i -lt 100 ] && kill -0 "$pid" 2>/dev/null; do
        sleep 0.1
        i=$((i + 1))
      done
    fi
  '';
in
{
  options.providers.services.initrd.backend = lib.mkOption {
    type = with lib.types; nullOr (enum [ "perp" ]);
  };

  config = lib.mkMerge [
    # not only with the initrd enabled: the units' type reads the readiness
    (lib.mkIf (cfg.backend == "perp") {
      providers.services.initrd = {
        child = toString child;
        stop = toString stop;

        # as on the system
        features.native.readiness = [
          "fork"
        ];

        # harmonix's probes, through hlib.readiness.scriptFor
        features.emulated.readiness = [
          "waitFor.socket"
          "waitFor.path"
          "waitFor.check"
        ];
      };
    })

    (lib.mkIf (config.boot.initrd.enable && cfg.backend == "perp") {
      boot.initrd.contents = [
        { source = initrd.tree; }
      ]
      ++ hlib.backends.contentsOf "perp" [
        "${references}"
        (bin "perpd")
      ];
    })
  ];
}
