# Compiles a set of units into an s6-rc database. The system, each user's tree and the initrd
# build theirs with it.
{
  pkgs,
  lib,
  hlib,
  # the prefix that runs a unit as its user and group (hlib.emulation.group), or null to use
  # s6-setuidgid, which takes a user only
  switchUser ? null,
  # the scope hlib.emulation places units in (`{ }` for the system, `{ user = name; }` for a
  # user's tree), or null for none
  cgroups ? null,
  # a user's graphical units, by name
  graphical ? [ ],
}:
let
  inherit (hlib.units) kindOf variantOf readinessOf;
  commandOf = unit: (variantOf unit).command or null;

  s6rc = hlib.packages.s6.s6-rc;

  graphicalBundle = "providers-services-graphical";

  # s6-rc dependencies bind lifetimes: stopping or restarting a unit restarts what depends on it.
  # A switch brings everything back up afterwards, so dependants restart rather than stay down.
  dependencies = unit: lib.concatMapStrings (dep: "${dep}\n") unit.requires;

  # null unless this unit is a service with a waitFor readiness
  waitScript =
    name: unit:
    if kindOf unit == "service" then hlib.readiness.scriptFor name (variantOf unit).readiness else null;

  # `logs`: unit name -> logger argv or null
  runScript =
    logs: name: unit:
    hlib.shell.write "${name}-run" ''
      ${lib.optionalString (unit.path != [ ]) "export PATH=${lib.makeBinPath unit.path}:$PATH"}
      ${lib.concatStringsSep "\n" (
        lib.mapAttrsToList (k: v: "export ${k}=${lib.escapeShellArg v}") unit.environment
      )}
      ${lib.optionalString ((logs.${name} or null) != null) ''
        # stdout and stderr to the unit's logger
        ${hlib.shell.logTo logs.${name}}
      ''}
      ${
        lib.optionalString (waitScript name unit != null) ''
          # waitFor: wait in the background, then notify s6 on fd 3
          (
            ${waitScript name unit}
            printf '\n' >&3
          ) &
          # the daemon must not inherit it: sysklogd reads an open fd 3 as a passed socket
          exec 3>&-
        ''
      }exec ${lib.optionalString (cgroups != null) (hlib.emulation.cgroupEnter cgroups name unit)}${
        let
          prefix = if switchUser == null then null else switchUser unit;
        in
        if unit.user == null then
          ""
        else if prefix != null then
          prefix
        else
          "${lib.getExe' hlib.packages.s6.s6 "s6-setuidgid"} ${unit.user} "
      }${commandOf unit}${
        # s6 readiness: append the daemon's flag with fd 3 (services only)
        lib.optionalString (
          kindOf unit == "service" && readinessOf unit == "s6" && (variantOf unit).readiness.s6.flag != null
        ) " ${(variantOf unit).readiness.s6.flag} 3"
      }
    '';

  # one directory per unit, in the source layout s6-rc-compile expects
  unitDir =
    logs: name: unit:
    let
      kind = kindOf unit;
    in
    ''
      mkdir -p $out/source/${name}
      printf '%s\n' ${if kind == "service" then "longrun" else "oneshot"} > $out/source/${name}/type
      printf '%s' ${lib.escapeShellArg (dependencies unit)} > $out/source/${name}/dependencies
    ''
    + (
      # `run` is an executable, so it is linked. `up` is an execline command line, so the
      # script's path is written into it.
      if kind == "service" then
        ''
          ln -s ${runScript logs name unit} $out/source/${name}/run
        ''
        # `s6` and `waitFor` both notify on fd 3; `fork` does not notify
        +
          lib.optionalString
            (lib.elem (readinessOf unit) [
              "s6"
              "waitFor"
            ])
            ''
              printf '3\n' > $out/source/${name}/notification-fd
            ''
      else
        ''
          printf '%s\n' ${runScript logs name unit} > $out/source/${name}/up
        ''
    )
    # what the unit leaves behind dies with it: after a service exits, or when a oneshot is
    # brought down
    + (
      let
        kill = if cgroups == null then null else hlib.emulation.cgroupKill cgroups name unit;
      in
      lib.optionalString (kill != null) (
        if kind == "service" then
          ''
            ln -s ${hlib.shell.write "${name}-finish" "exec ${kill}"} $out/source/${name}/finish
          ''
        else
          ''
            printf '%s\n' ${lib.escapeShellArg kill} > $out/source/${name}/down
          ''
      )
    )
    + lib.optionalString ((variantOf unit).startTimeout or null != null) ''
      printf '%d\n' ${toString ((variantOf unit).startTimeout * 1000)} > $out/source/${name}/timeout-up
    ''
    + lib.optionalString ((variantOf unit).stopTimeout or null != null) ''
      printf '%d\n' ${toString ((variantOf unit).stopTimeout * 1000)} > $out/source/${name}/timeout-down
    '';

  # A bundle of `names`, started and stopped as one.
  bundle = name: names: ''
    mkdir -p $out/source/${name}
    printf 'bundle\n' > $out/source/${name}/type
    printf '%s' ${
      lib.escapeShellArg (lib.concatMapStrings (n: "${n}\n") names)
    } > $out/source/${name}/contents
  '';

  # Compiles a unit set into a database, so configuration errors fail the build. `everything` is
  # what starts with it: all but the units in `graphical`, which are a bundle of their own.
  databaseFor =
    label: units: logs:
    pkgs.runCommand "s6-rc-database-${label}" { nativeBuildInputs = [ s6rc ]; } ''
      mkdir -p $out
      ${lib.concatStrings (lib.mapAttrsToList (unitDir logs) units)}

      ${bundle "everything" (lib.attrNames (builtins.removeAttrs units graphical))}
      ${lib.optionalString (graphical != [ ]) (bundle graphicalBundle graphical)}

      s6-rc-compile $out/db $out/source
    '';
in
{
  inherit databaseFor graphicalBundle;
}
