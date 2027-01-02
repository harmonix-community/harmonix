# perp service trees from a set of units. The system, each user's tree and the initrd build
# theirs with it.
{
  pkgs,
  lib,
  hlib,
}:
let
  perp = hlib.packages.perp;
  bin = name: "${perp}/bin/${name}";

  inherit (hlib.units) kindOf variantOf;

  # busybox for harmonix's own scripts: the inherited PATH is not guaranteed
  toolsPath = "export PATH=${lib.makeBinPath [ pkgs.busybox ]}:\${PATH:-}";
  # the PATH perpd passes on to its services, kept before toolsPath (see startPerpd)
  keepPath = "inherited=\${PATH-}";
  touch = lib.getExe' pkgs.busybox "touch";
  rm = lib.getExe' pkgs.busybox "rm";

  # runs the command as the unit's user and group, through a shell: commands are command lines
  runAs =
    unit:
    lib.optionalString (unit.user != null || unit.group != null) (
      "${bin "runuid"} -s"
      + lib.optionalString (unit.group != null) " -g ${lib.escapeShellArg unit.group}"
      + " ${lib.escapeShellArg (if unit.user != null then unit.user else "root")} "
    );

  # Succeeds unless the service has a process or is about to get one. From the first three
  # characters perpls has for it: perpok does not tell a stopped service from a running one.
  isDown =
    base: name:
    "{ case \"$(${bin "perpls"} -b ${base} ${name} 2>/dev/null)\" in \"[+ +\"* | \"[+ !\"*) false ;; esac; }";

  commandOf = unit: "${runAs unit}${hlib.shell.sh} -c ${lib.escapeShellArg (variantOf unit).command}";

  # One tree: its service directories, how perpd runs over them, and its unit states.
  # `base`: where the service directories are, `control`: perpd's control directory, `latchDir`:
  # readiness latches. `label` names the derivations.
  treeFor =
    {
      label,
      base,
      control,
      latchDir,
      units,
      logCommands,
      fingerprintOf,
      # units perpd leaves down until told otherwise
      held ? [ ],
      # the scope hlib.emulation places units in (`{ }` for the system, `{ user = name; }` for a
      # user's tree), or null for none
      cgroups ? null,
    }:
    let
      bootSide = hlib.shutdown.bootSideOf units;

      rcMain =
        name: unit:
        let
          kind = kindOf unit;
          latch = "${latchDir}/${name}.ready";
          enter = lib.optionalString (cgroups != null) (hlib.emulation.cgroupEnter cgroups name unit);
          # services only: perpd resets a oneshot as soon as it finishes, not when it stops
          kill =
            if cgroups == null || kind != "service" then null else hlib.emulation.cgroupKill cgroups name unit;
          readiness =
            if kind == "service" then
              let
                s = hlib.readiness.scriptFor name (variantOf unit).readiness;
              in
              if s == null then null else lib.removeSuffix "\n" (toString s)
            else
              null;
        in
        hlib.shell.write "perp-${name}-rc.main" ''
          # absolute paths, not coreutils on PATH: the unit would inherit it
          case "$1" in
          start)
            ${lib.optionalString (logCommands.${name} != null) "exec 2>&1"}
            ${rm} -f ${latch}
            ${lib.concatMapStrings (dep: hlib.readiness.waitForPath "${latchDir}/${dep}.ready") unit.requires}
            ${lib.optionalString (unit.path != [ ]) "export PATH=${lib.makeBinPath unit.path}:$PATH"}
            ${lib.concatStrings (
              lib.mapAttrsToList (k: v: "export ${k}=${lib.escapeShellArg (toString v)}\n") unit.environment
            )}
            ${
              if kind == "oneshot" then
                ''
                  # latched on success only, so a failed oneshot holds its dependents
                  ${enter}${commandOf unit} && ${touch} ${latch}
                ''
              else if readiness == null then
                ''
                  # fork readiness: up once started
                  ${touch} ${latch}
                  exec ${enter}${commandOf unit}
                ''
              else
                ''
                  # waitFor readiness: wait beside the service, latch on success
                  ( ${readiness} && ${touch} ${latch} ) &
                  exec ${enter}${commandOf unit}
                ''
            }
            ;;
          reset)
            ${lib.optionalString (kind == "service") "${rm} -f ${latch}"}
            ${lib.optionalString (kill != null) "# what the unit left behind dies with it\n${kill}"}
            ;;
          esac
        '';

      # rc.log pipes rc.main's stdout into the unit's logger, if it has one. It waits for the
      # unit's requires first, as rc.main does: one of them may mount where the logger writes.
      rcLog =
        name: unit: argv:
        hlib.shell.write "perp-${name}-rc.log" ''
          ${lib.concatMapStrings (dep: hlib.readiness.waitForPath "${latchDir}/${dep}.ready") unit.requires}
          exec ${lib.escapeShellArgs argv}
        '';
    in
    rec {
      inherit bootSide;

      # every unit's service directory, copied to `base` before perpd starts
      tree = pkgs.runCommand "perp-${label}" { } (
        ''
          mkdir $out
        ''
        + lib.concatStrings (
          lib.mapAttrsToList (name: unit: ''
            mkdir $out/${name}
            ln -s ${rcMain name unit} $out/${name}/rc.main
            ${lib.optionalString (logCommands.${name} != null)
              "ln -s ${rcLog name unit logCommands.${name}} $out/${name}/rc.log"
            }
            echo ${fingerprintOf name} > $out/${name}/fingerprint
            ${lib.optionalString (kindOf unit == "oneshot") "touch $out/${name}/flag.once"}
            ${lib.optionalString (lib.elem name held) "touch $out/${name}/flag.down"}
          '') bootSide
        )
      );

      # marks every service active, then runs perpd
      startPerpd = ''
        mkdir -p ${latchDir}
        ln -sfn ${control} ${base}/.control
        for d in ${base}/*/; do chmod +t "$d"; done
        # services inherit this PATH, and nothing of toolsPath
        if [ -n "$inherited" ]; then export PATH="$inherited"; else unset PATH; fi
        exec ${bin "perpd"} ${base}
      '';

      status = toString (
        hlib.shell.write "perp-status" (
          lib.concatStrings (
            lib.mapAttrsToList (name: unit: ''
              state=running
              ${
                # a oneshot keeps its latch, a service does not
                lib.optionalString (kindOf unit == "oneshot") "[ ! -e ${latchDir}/${name}.ready ] || state='done'"
              }
              if [ "$state" = running ] && ${isDown base name}; then state=stopped; fi
              printf '%s\t%s\n' ${name} "$state"
            '') bootSide
          )
        )
      );
    };
in
{
  inherit
    perp
    bin
    isDown
    toolsPath
    keepPath
    treeFor
    ;
}
