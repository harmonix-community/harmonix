# OpenRC runscripts from units. The system, each user's tree and the initrd build theirs with
# it.
{
  pkgs,
  lib,
  openrc,
  hlib,
}:
let
  inherit (hlib.units) kindOf variantOf;

  # `need`, not `after`, so a failed dependency blocks the start. Edges to units this backend
  # does not emit are dropped, or openrc would refuse the service.
  dependsOf =
    units: unit:
    let
      real = lib.filter (dep: units ? ${dep}) unit.requires;
    in
    if real == [ ] then
      # `:` because an empty shell function is a syntax error
      ":"
    else
      "need ${lib.concatStringsSep " " real}";

  # openrc has no per-service PATH, so the script sets it
  environmentOf =
    unit:
    lib.optionalString (unit.path != [ ]) ''
      export PATH=${lib.makeBinPath unit.path}''${PATH:+:$PATH}
    ''
    + lib.concatStrings (
      lib.mapAttrsToList (k: v: "export ${k}=${lib.escapeShellArg v}\n") unit.environment
    );

  # waitFor readiness is polled in start_post (services only)
  waitForBlock =
    name: unit:
    let
      v = variantOf unit;
    in
    lib.optionalString (lib.head (lib.attrNames v.readiness) == "waitFor") ''
      start_post() {
        ${hlib.readiness.scriptFor name v.readiness}
      }
    '';

  # `scope`: the units edges may point at, their log commands, and the scope hlib.emulation
  # places units in (`cgroups`: `{ }` for the system, `{ user = name; }` for a user's tree), if any
  runscriptFor =
    scope: name: unit:
    let
      kind = kindOf unit;
      v = variantOf unit;
      # supervise-daemon takes the program and arguments separately. The command is split on
      # spaces; arguments containing spaces need a script.
      words = lib.splitString " " v.command or "";

      logged = (scope.logCommands.${name} or null) != null;

      cgroups = scope.cgroups or null;
      join = lib.optionalString (cgroups != null) (hlib.emulation.cgroupJoin cgroups name unit);
      kill = if cgroups == null then null else hlib.emulation.cgroupKill cgroups name unit;

      # supervise-daemon pipes stdout and stderr to separate logger processes, and two loggers
      # on one directory race for its lock. So a logged service has its stderr joined to stdout
      # and one logger. `exec` keeps the pid supervise-daemon watches. command_args is eval'd.
      program = if logged then lib.getExe pkgs.dash else lib.head words;
      programArgs =
        (lib.optionalString logged "-c 'exec \"$@\" 2>&1' sh ${lib.head words} ")
        + lib.concatStringsSep " " (lib.tail words);

      # a oneshot runs in start(), as root, so it changes user itself
      oneshotCommand =
        if unit.user == null then
          v.command
        else
          "${hlib.shutdown.asUser unit}/bin/sh -c ${lib.escapeShellArg v.command}";
    in
    pkgs.writeScript "openrc-${name}" (
      ''
        #!${openrc}/bin/openrc-run

        description=${lib.escapeShellArg (if unit.description == null then name else unit.description)}

        depend() {
          ${dependsOf scope.units unit}
        }

        ${environmentOf unit}
      ''
      + lib.optionalString (join != "") ''
        # harmonix places the unit in its own cgroup, not openrc's flat openrc.<name>
        rc_cgroup_mode=none

        # supervise-daemon and the daemon inherit it from this process
        start_pre() {
          ${join}
        }

        # what the unit leaves behind dies with it
        stop_post() {
          ${kill}
        }
      ''
      + (
        if kind == "oneshot" then
          ''
            # started once the command returns
            start() {
              ${
                if (scope.logCommands.${name} or null) == null then
                  oneshotCommand
                else
                  ''
                    # through the logger; the exit status comes back on fd 3 (sh has no pipefail)
                    rc=$( { { ${oneshotCommand}; echo $? >&3; } 2>&1 | ${
                      lib.escapeShellArgs scope.logCommands.${name}
                    } >/dev/null; } 3>&1 )
                    return "$rc"
                  ''
              }
            }

            stop() {
              return 0
            }
          ''
        else
          ''
            supervisor=supervise-daemon
            command=${lib.escapeShellArg program}
            command_args=${lib.escapeShellArg programArgs}
            ${lib.optionalString (unit.user != null) ''
              command_user=${
                lib.escapeShellArg (unit.user + lib.optionalString (unit.group != null) ":${unit.group}")
              }
            ''}
            ${lib.optionalString logged ''
              # openrc-run passes it on inside `eval "..."`, so it is escaped for that too
              output_logger=${
                lib.escapeShellArg (
                  lib.escape [ "\\" "\"" "$" "`" ] (lib.escapeShellArgs scope.logCommands.${name})
                )
              }
            ''}
            ${waitForBlock name unit}
          ''
      )
    );
in
{
  inherit runscriptFor;
}
