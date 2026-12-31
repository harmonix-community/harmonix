# Scripts for the booted system, run by programs.sh.package. Each is checked at build time as
# POSIX sh (set -o pipefail allowed: POSIX.1-2024 has it), so it runs under any POSIX shell.
{
  lib,
  pkgs,
  config,
  ...
}:
let
  shellcheck = lib.getExe pkgs.buildPackages.shellcheck;

  # SC3040: pipefail, which POSIX.1-2024 added. SC2043: a loop over a list from Nix may have one
  # item.
  check = file: "${shellcheck} --shell=sh --severity=warning --exclude=SC3040,SC2043 ${file}";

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
      meta.mainProgram = name;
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
}
