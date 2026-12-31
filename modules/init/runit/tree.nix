# runit service directories from a set of units. The system, each user's tree and the initrd
# build theirs with it.
#
# runit has no dependencies: every service starts at once. So each unit touches a latch file
# once it is ready, and waits for its dependencies' latch files before starting. Latches are
# never removed while running, so edges only gate starting.
{
  pkgs,
  lib,
  hlib,
}:
let
  inherit (hlib.units) kindOf variantOf readinessOf;

  # run scripts get a bare environment, so commands are absolute paths
  mkdir = lib.getExe' pkgs.coreutils "mkdir";
  sleep = lib.getExe' pkgs.coreutils "sleep";
  touch = lib.getExe' pkgs.coreutils "touch";

  # runsv does not give a service its own session, which e.g. agetty needs for a controlling
  # terminal. `setsid` here does not fork.
  setsid = "${pkgs.util-linux}/bin/setsid";

  latch = latchDir: name: "${latchDir}/${name}.ready";

  # waits for each dependency's latch
  waitFor =
    latchDir: unit:
    lib.concatMapStrings (dep: hlib.readiness.waitForPath (latch latchDir dep)) unit.requires;

  # a finished oneshot must not exit, or runsv restarts it
  park = "exec ${sleep} infinity";

  # drops privileges for `user`/`group`
  chpst = lib.getExe' pkgs.runit "chpst";
  asUser =
    unit:
    if unit.user == null then
      ""
    else
      "${chpst} -u ${unit.user}${lib.optionalString (unit.group != null) ":${unit.group}"} ";

  # `cgroups`: the scope hlib.emulation places units in (`{ }` for the system, `{ user = name; }`
  # for a user's tree), or null for none
  runScript =
    cgroups: latchDir: name: unit:
    let
      kind = kindOf unit;
      v = variantOf unit;
      enter = lib.optionalString (cgroups != null) (hlib.emulation.cgroupEnter cgroups name unit);
    in
    pkgs.writeShellScript "${name}-run" (
      ''
        exec 2>&1
        ${lib.optionalString (unit.path != [ ]) "export PATH=${lib.makeBinPath unit.path}:\$PATH"}
        ${lib.concatStrings (
          lib.mapAttrsToList (k: val: "export ${k}=${lib.escapeShellArg val}\n") unit.environment
        )}
        ${mkdir} -p ${latchDir}
        ${waitFor latchDir unit}
      ''
      + (
        if kind == "oneshot" then
          ''
            # latched on success only, so a failed oneshot holds its dependants
            ( ${enter}${asUser unit}${v.command} ) && ${touch} ${latch latchDir name}
            ${park}
          ''
        else if readinessOf unit == "waitFor" then
          ''
            # wait in the background, then latch
            ( ${hlib.readiness.scriptFor name v.readiness}
              ${touch} ${latch latchDir name} ) &
            exec ${setsid} ${enter}${asUser unit}${v.command}
          ''
        else
          ''
            # fork readiness: latch immediately
            ${touch} ${latch latchDir name}
            exec ${setsid} ${enter}${asUser unit}${v.command}
          ''
      )
    );

  # Service directories, built in the store and copied somewhere writable before scanning
  # (runsv writes `supervise/` into each). Only the system tree has fingerprints; user trees
  # are not switched.
  serviceTree =
    {
      label,
      units,
      latchDir,
      fingerprints ? null,
      cgroups ? null,
      # unit name -> logger argv or null; runsv pipes the unit's output into log/run
      logCommands ? { },
    }:
    pkgs.runCommand "runit-services-${label}" { } ''
      mkdir -p $out
      ${lib.concatStringsSep "\n" (
        lib.mapAttrsToList (name: unit: ''
          mkdir -p $out/${name}
          ln -s ${runScript cgroups latchDir name unit} $out/${name}/run
          ${
            let
              kill = if cgroups == null then null else hlib.emulation.cgroupKill cgroups name unit;
            in
            lib.optionalString (kill != null) ''
              # what the unit leaves behind dies with it
              ln -s ${pkgs.writeShellScript "${name}-finish" "exec ${kill}"} $out/${name}/finish
            ''
          }
          ${lib.optionalString ((logCommands.${name} or null) != null) ''
            mkdir -p $out/${name}/log
            # after the unit's requires, as its run script waits: one of them may mount where the
            # logger writes
            ln -s ${pkgs.writeShellScript "${name}-log" ''
              ${mkdir} -p ${latchDir}
              ${waitFor latchDir unit}
              exec ${lib.escapeShellArgs logCommands.${name}}
            ''} $out/${name}/log/run
          ''}
          ${lib.optionalString (fingerprints != null) ''
            printf '%s' ${lib.escapeShellArg fingerprints.${name}} > $out/${name}/fingerprint
          ''}
        '') units
      )}
    '';
in
{
  inherit mkdir serviceTree;
}
