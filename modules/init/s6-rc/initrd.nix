# s6-rc in the initrd, under harmonix-initrd: its own s6-svscan, and a database of the initrd's
# units.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.providers.services.initrd;
  s6rc = hlib.packages.s6.s6-rc;
  inherit (import ./tree.nix { inherit pkgs lib hlib; }) databaseFor;

  units = hlib.backends.initrdUnits {
    inherit (cfg) failureCommand;
  } (lib.filterAttrs (_: u: u.enable) cfg.units);

  database = databaseFor "initrd" units cfg.log.commands;

  # The store paths the database's files name, as a text file contentsOf follows: it does not
  # look inside directories.
  references = pkgs.runCommand "s6-rc-initrd-references" { } ''
    grep -rhoaE '${builtins.storeDir}/[a-z0-9]{32}-[A-Za-z0-9+._?=-]+(/[A-Za-z0-9+._?=@%-]+)*' ${database}/db | sort -u > $out
  '';

  # not the system's: /run moves along to it
  live = "/run/initrd-s6-rc";
  scanDir = "/run/initrd-s6-rc-service";

  # s6-rc-init needs s6-svscan accepting commands, which it reports with a newline on `-d`; a
  # fifo hands it over
  ready = "/run/initrd-s6-svscan.ready";
  child = pkgs.writeScript "s6-rc-initrd" ''
    #!/bin/sh
    set -e
    PATH=${hlib.packages.s6.s6}/bin:${s6rc}/bin:${pkgs.execline}/bin:/bin:/sbin
    export PATH

    mkdir -p ${scanDir}
    rm -f ${ready}
    mkfifo ${ready}
    (
      read -r _ < ${ready}
      rm -f ${ready}
      s6-rc-init -c ${database}/db -l ${live} ${scanDir}
      exec s6-rc -l ${live} -v2 -up change everything
    ) &

    exec s6-svscan -d 3 ${scanDir} 3>${ready}
  '';

  # every unit down in dependency order, then the scanner exits
  stop = pkgs.writeScript "s6-rc-initrd-stop" ''
    #!/bin/sh
    ${s6rc}/bin/s6-rc -l ${live} -v2 -bDa change || :
    ${hlib.packages.s6.s6}/bin/s6-svscanctl -t ${scanDir} || :
  '';
in
{
  options.providers.services.initrd.backend = lib.mkOption {
    type = with lib.types; nullOr (enum [ "s6-rc" ]);
  };

  config = lib.mkMerge [
    # not only with the initrd enabled: the units' type reads the readiness
    (lib.mkIf (cfg.backend == "s6-rc") {
      providers.services.initrd = {
        child = toString child;
        stop = toString stop;

        # as on the system
        features.native.readiness = [
          "fork"
          "s6"
        ];

        # harmonix's probes, through hlib.readiness.scriptFor
        features.emulated.readiness = [
          "waitFor.socket"
          "waitFor.path"
          "waitFor.check"
        ];
      };
    })

    (lib.mkIf (config.boot.initrd.enable && cfg.backend == "s6-rc") {
      boot.initrd.contents = [
        { source = "${database}/db"; }
      ]
      ++ hlib.backends.contentsOf "s6-rc" [
        "${references}"
        # s6-rc waits on the supervisors through it, by a path compiled in
        "${hlib.packages.s6.s6}/libexec/s6-ftrigrd"
      ];
    })
  ];
}
