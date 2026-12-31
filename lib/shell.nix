# Scripts for the booted system, run by programs.sh.package. With programs.sh.check, each is
# checked at build time as POSIX sh (set -o pipefail allowed: POSIX.1-2024 has it), so it runs
# under any POSIX shell.
{
  lib,
  pkgs,
  config,
  ...
}:
let
  shellcheck = lib.getExe pkgs.buildPackages.shellcheck;
  busybox = lib.getExe' pkgs.busybox;

  # SC3040: pipefail, which POSIX.1-2024 added. SC2043: a loop over a list from Nix may have one
  # item.
  check =
    if config.programs.sh.check or true then
      file: "${shellcheck} --shell=sh --severity=warning --exclude=SC3040,SC2043 ${file}"
    else
      _: "";

  # `destination` as in pkgs.writeTextFile
  writeWith =
    destination: name: text:
    pkgs.writeTextFile {
      inherit name destination;
      executable = true;
      text = ''
        #!${sh}
        ${text}
      '';
      checkPhase = check "$target";
      # only for $out/bin: hlib.types.program would read it as <out>/bin/<name>
      meta = lib.optionalAttrs (destination != "") { mainProgram = name; };
    };

  sh = lib.getExe config.programs.sh.package;
in
{
  # the shell itself, for `sh -c` and the like
  inherit sh;

  # a script at the root of its store path, like pkgs.writeShellScript
  write = writeWith "";

  # a script in $out/bin, like pkgs.writeShellScriptBin
  writeBin = name: writeWith "/bin/${name}" name;

  # like pkgs.writeShellApplication: `runtimeInputs` on PATH, and -eu set
  application =
    {
      name,
      text,
      runtimeInputs ? [ ],
    }:
    writeWith "/bin/${name}" name ''
      set -eu
      ${lib.optionalString (
        runtimeInputs != [ ]
      ) "export PATH=${lib.makeBinPath runtimeInputs}\${PATH:+:$PATH}"}
      ${text}
    '';

  # A compiled program at the root of its store path that execs `argv`, followed by its own
  # arguments: a script that would only `exec`, without a shell.
  wrap =
    name: argv:
    pkgs.runCommand name
      {
        nativeBuildInputs = [ pkgs.buildPackages.makeBinaryWrapper ];
      }
      ''
        makeBinaryWrapper ${lib.escapeShellArg (lib.head argv)} $out ${
          lib.concatMapStringsSep " " (a: "--add-flag ${lib.escapeShellArg a}") (lib.tail argv)
        }
      '';

  # Lines that send the script's stdout and stderr to `argv`, which stays its child after an
  # exec, as bash's `exec > >(...)` would. Through a fifo, removed once both ends are open.
  logTo = argv: ''
    log=$(${busybox "mktemp"} -d) || exit 1
    ${busybox "mkfifo"} "$log/fifo"
    exec ${lib.escapeShellArgs argv} < "$log/fifo" &
    exec > "$log/fifo" 2>&1
    ${busybox "rm"} -r "$log"
  '';
}
