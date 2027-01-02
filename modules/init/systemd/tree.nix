# Unit files from units: naming, and each unit's [Unit] and [Service] sections. The system and
# each user's tree render theirs with it.
{
  pkgs,
  lib,
  hlib,
  # StandardOutput= and StandardError= for every unit
  standardOutput,
  # a user's tree, whose units the manager places in its own slices
  userTree ? false,
  # a unit's name -> a target whose stop stops it, or null
  partOf ? _: null,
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

      ++ lib.optional (partOf name != null) "PartOf=${partOf name}"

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
      hlib.shell.write "${name}-run" ''
        ${lib.optionalString (argv != null) (hlib.shell.logTo argv)}
        ${lib.optionalString (kindOf unit != "oneshot") "exec "}${(variantOf unit).command}
      ''
    );

  # cgroup v2 files, as the systemd properties that write them
  cgroupProperties = {
    "cpu.weight" = "CPUWeight";
    "io.weight" = "IOWeight";
    "memory.min" = "MemoryMin";
    "memory.low" = "MemoryLow";
    "memory.high" = "MemoryHigh";
    "memory.max" = "MemoryMax";
    "memory.swap.max" = "MemorySwapMax";
    "memory.zswap.max" = "MemoryZSwapMax";
    "pids.max" = "TasksMax";
    "cpuset.cpus" = "AllowedCPUs";
    "cpuset.mems" = "AllowedMemoryNodes";
  };

  cgroupSettingLines = lib.mapAttrsToList (
    file: value:
    let
      property =
        cgroupProperties.${file}
          or (throw "providers.services: systemd has no property that sets the cgroup file ${file}");
      text = toString value;
    in
    "${property}=${if text == "max" then "infinity" else text}"
  );

  # A unit's cgroup: its slice, settings and delegation. KillMode=mixed is the contract's stop:
  # the main process is signalled, then whatever is left is killed. A unit without a cgroup of
  # its own still has one under systemd; only its main process is stopped.
  cgroupLines =
    unit:
    if unit.cgroup.enable then
      lib.optional (!userTree) "Slice=${unit.cgroup.parent}.slice"
      ++ cgroupSettingLines unit.cgroup.settings
      ++ lib.optional unit.cgroup.delegate "Delegate=yes"
      ++ [ "KillMode=mixed" ]
    else
      [ "KillMode=process" ];

  # a top-level group from providers.services.cgroups, as a slice
  sliceFor = group: settings: ''
    [Unit]
    Description=${group}
    DefaultDependencies=no
    Before=slices.target

    ${section "Slice" (cgroupSettingLines settings)}
  '';

  serviceSection =
    logs: name: unit:
    let
      v = variantOf unit;
    in
    section "Service" (
      cgroupLines unit
      ++ typeLines name unit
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
    sliceFor
    ;
}
