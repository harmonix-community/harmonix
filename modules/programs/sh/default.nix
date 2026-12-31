{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.sh;
in
{
  imports = [
    (lib.mkRemovedOptionModule [ "environment" "binsh" ]
      "use programs.sh.package instead - this option takes a package instead of a path to an executable"
    )
  ];

  options.programs.sh.package = lib.mkOption {
    type = lib.types.package;
    default = pkgs.dash;
    defaultText = lib.literalExpression "pkgs.dash";
    example = lib.literalExpression ''
      pkgs.busybox.overrideAttrs (o: {
        meta = o.meta // { mainProgram = "ash"; };
      });
    '';
    description = ''
      The POSIX shell linked to `/bin/sh`, and the one harmonix's own scripts run with. It must
      be POSIX-compliant.
    '';
  };

  options.programs.sh.check = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = ''
      Whether to check harmonix's scripts with shellcheck when they are built, as POSIX sh.
      Building shellcheck needs GHC where no binary cache has it.
    '';
  };

  config = {
    system.activation.scripts.binsh = ''
      mkdir -p -m 0755 /bin

      # required /bin/sh symlink
      ln -sfn "${lib.getExe cfg.package}" /bin/sh
    '';
  };
}
