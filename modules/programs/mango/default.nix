{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.mango;

  # the session's DesktopNames=, and XDG_CURRENT_DESKTOP
  desktopNames = [
    "mango"
    "wlroots"
  ];

  sessionFile = pkgs.writeTextDir "share/wayland-sessions/mango.desktop" ''
    [Desktop Entry]
    Encoding=UTF-8
    Name=Mango
    DesktopNames=${lib.concatStringsSep ";" desktopNames}
    Comment=mango WM
    Exec=${
      config.providers.services.user.sessionCommand {
        payload = [ (lib.getExe cfg.package) ];
        sessionEnv = config.providers.services.user.waylandSessionEnv;
        inherit desktopNames;
        log = "mango";
      }
    }
    Icon=mango
    Type=Application
  '';

  mango' = pkgs.mango or pkgs.mangowc;

  udevApi = config.providers.devices.libudev;

  libinput = pkgs.libinput.override (
    lib.optionalAttrs (udevApi != null) {
      udev = udevApi;
      wacomSupport = false;
    }
  );
in
{
  imports = [
    (lib.mkRenamedOptionModule [ "programs" "mangowc" ] [ "programs" "mango" ])
  ];

  options.programs.mango = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [mango](${pkgs.mango.meta.homepage}).
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = mango'.override (
        o:
        let
          wlrootsAttr = lib.head (lib.filter (lib.hasPrefix "wlroots") (lib.attrNames o));
        in
        {
          inherit libinput;
          ${wlrootsAttr} = o.${wlrootsAttr}.override { inherit libinput; };
        }
      );
      defaultText = lib.literalExpression "pkgs.mango";
      description = ''
        The package to use for `mango`.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    providers.graphical.sessions.mango.type = "wayland";

    environment.systemPackages = [
      cfg.package

      # override wayland session with one that includes absolute paths + the session launcher
      (lib.hiPrio sessionFile)
    ];
  };
}
