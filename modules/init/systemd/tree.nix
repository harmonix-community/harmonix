# Unit files from units: naming, and each unit's [Unit] and [Service] sections. The system and
# each user's tree render theirs with it.
{
  pkgs,
  lib,
  hlib,
  # StandardOutput= and StandardError= for every unit
  standardOutput,
}:
let
  inherit (hlib.units)
    kindOf
    variantOf
    readinessOf
    waitKindOf
    ;

  # ---- naming ----
  #
  # Every unit is prefixed, so it cannot replace one of systemd's own (`rescue`, `emergency`).
  # `harmonix-*` is also how `ctl.status` and `switch.list` select our units.
  prefix = "harmonix-";

  # every unit is a `.service`; oneshots use `Type=oneshot`
  unitOf = name: _: "${prefix}${name}.service";

  # A dependency's unit name, looked up in the unit's own tree (system or a user's).
  unitIn =
    scope: name: if scope ? ${name} then unitOf name scope.${name} else "${prefix}${name}.service";

  rootTarget = "${prefix}default.target";
  latchService = "${prefix}shutdown.service";

  # ---- rendering ----

  # Quoted, or `Environment=A=b c` silently drops the value after the space.
  envValue = v: ''"'' + lib.escape [ ''"'' "\\" ] (toString v) + ''"'';

  section =
    heading: lines:
    "[${heading}]\n" + lib.concatMapStrings (l: l + "\n") (lib.filter (l: l != null) lines);

  # Dependencies as `Requires=` plus `After=`. Without `After=` both start at once; `Wants=`
  # would not wait for readiness. Not `BindsTo=`, which would stop a unit when its dependency
  # stops. An explicitly stopped dependency still propagates; `switch.deactivate` handles that.
  depsOf =
    scope: name: unit:
    map (unitIn scope) unit.requires;

  unitSection =
    scope: name: unit:
    let
      deps = depsOf scope name unit;
    in
    section "Unit" (
      [ "Description=${unit.description}" ]
      ++ lib.optionals (deps != [ ]) [
        "Requires=${lib.concatStringsSep " " deps}"
        "After=${lib.concatStringsSep " " deps}"
      ]

      # Restart forever, like the other backends. Belongs in [Unit]; in [Service] it is ignored.
      ++ lib.optional (kindOf unit == "service") "StartLimitIntervalSec=0"
    );

  # Readiness as `Type=`:
  # - notify: `Type=notify`
  # - fork: `Type=simple`
  # - waitFor.pidfile: `Type=forking` with `PIDFile=`
  # - other waitFor kinds: `Type=simple` plus the readiness command as `ExecStartPost=`, which
  #   `After=` waits for.
  typeLines =
    name: unit:
    let
      v = variantOf unit;
      wait = waitKindOf unit;
      ready = readinessOf unit;
    in
    if kindOf unit == "oneshot" then
      [
        "Type=oneshot"

        # stays active after exit, so later dependents do not re-run it
        "RemainAfterExit=yes"
      ]
    else
      (
        if ready == "notify" then
          [ "Type=notify" ]
        else if wait == "pidfile" then
          [
            "Type=forking"
            "PIDFile=${v.readiness.waitFor.pidfile.file}"
          ]
        else
          [ "Type=simple" ]
      )
      ++ lib.optional (
        wait != null && wait != "pidfile"
      ) "ExecStartPost=${hlib.readiness.scriptFor name v.readiness}"
      ++ [
        "Restart=always"

        # A restart must not restart dependents. Without this, `Requires=` propagates it.
        "RestartMode=direct"
      ];

  # A script that runs the command, as the other backends do, so systemd never parses it (`%` and
  # `$` stay literal). It pipes output to the unit's logger, if any, and execs a service, so the
  # service is the main process. `logs`: unit name -> logger argv or null.
  execOf =
    logs: name: unit:
    let
      argv = logs.${name} or null;
    in
    toString (
      pkgs.writeShellScript "${name}-run" ''
        ${lib.optionalString (argv != null) "exec > >(exec ${lib.escapeShellArgs argv}) 2>&1"}
        ${lib.optionalString (kindOf unit != "oneshot") "exec "}${(variantOf unit).command}
      ''
    );

  serviceSection =
    logs: name: unit:
    let
      v = variantOf unit;
    in
    section "Service" (
      typeLines name unit
      ++ [ "ExecStart=${execOf logs name unit}" ]
      ++ lib.optional (unit.user != null) "User=${unit.user}"
      ++ lib.optional (unit.group != null) "Group=${unit.group}"

      ++ lib.optional (unit.path != [ ]) "Environment=${envValue "PATH=${lib.makeBinPath unit.path}"}"
      ++ lib.mapAttrsToList (k: v': "Environment=${envValue "${k}=${toString v'}"}") unit.environment
      # always set: systemd defaults to 90s, the contract to no limit
      ++ [
        "TimeoutStartSec=${if v.startTimeout or null == null then "infinity" else toString v.startTimeout}"
      ]
      ++ lib.optional (v.stopTimeout or null != null) "TimeoutStopSec=${toString v.stopTimeout}"

      # There is no journald, so the default `journal` output would be lost. `syslog` is an
      # alias for `journal` since systemd 246.
      ++ [
        "StandardOutput=${standardOutput}"
        "StandardError=${standardOutput}"
      ]
    );

  renderUnit =
    scope: logs: name: unit:
    unitSection scope name unit + "\n" + serviceSection logs name unit;
in
{
  inherit
    prefix
    unitOf
    rootTarget
    latchService
    renderUnit
    ;
}
