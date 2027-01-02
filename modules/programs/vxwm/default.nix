{
  modules,
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.vxwm;

  # the session's DesktopNames=, and XDG_CURRENT_DESKTOP
  desktopNames = [ "vxwm" ];

  sessionFile = pkgs.writeTextDir "share/xsessions/vxwm.desktop" ''
    [Desktop Entry]
    Name=vxwm
    Comment=Versatile X Window Manager
    Exec=${
      config.providers.services.user.sessionCommand {
        payload = [ "${cfg.package}/bin/vxwm" ];
        inherit desktopNames;
        type = "x11";
        log = "vxwm";
      }
    }
    TryExec=${cfg.package}/bin/vxwm
    Type=Application
    DesktopNames=${lib.concatStringsSep ";" desktopNames}
  '';
in
{
  imports = [ modules.xorg ];

  options.programs.vxwm = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [vxwm](${pkgs.vxwm.meta.homepage}).
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.vxwm;
      defaultText = lib.literalExpression "pkgs.vxwm";
      description = "The package to use for `vxwm`.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.graphicalSessions.vxwm.type = "x11";

    programs.xorg.enable = true;

    environment.systemPackages = [
      cfg.package
      (lib.hiPrio sessionFile)
    ];
  };
}
