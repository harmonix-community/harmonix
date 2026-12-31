{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.coreutils;
in
{
  options.programs.coreutils.package = lib.mkOption {
    type = lib.types.package;
    default = pkgs.coreutils;
    defaultText = lib.literalExpression "pkgs.coreutils";
    example = lib.literalExpression "pkgs.busybox";
    description = ''
      The core utilities on the system PATH, such as `pkgs.coreutils`, `uutils`, `busybox` or
      `toybox`. harmonix's own scripts use busybox whatever this is.
    '';
  };

  config = {
    environment.systemPackages = [ cfg.package ];

    system.activation.scripts.usrbinenv = ''
      mkdir -p -m 0755 /usr/bin

      # required /usr/bin/env symlink
      ln -sfn ${lib.getExe' cfg.package "env"} /usr/bin/env
    '';
  };
}
