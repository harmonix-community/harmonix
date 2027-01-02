{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.autologin;

in
{
  imports = [ ./providers.services.nix ];

  options.services.autologin = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [autologin](${pkgs.autologin.meta.homepage}) as a system service.
      '';
    };

    user = lib.mkOption {
      type = lib.types.str;
      description = ''
        User account under which `autologin` runs.

        ::: {.note}
        You are responsible for ensuring the user exists before the `autologin` service starts.
        :::
      '';
    };

    command = lib.mkOption {
      type = lib.types.path;
      description = ''
        Command to execute once {option}`user` is logged in on `tty1`.
      '';
      example = lib.literalExpression ''
        hlib.shell.write "autologin" "exec ''${
          config.providers.services.user.sessionCommand {
            payload = [ (lib.getExe pkgs.labwc) ];
            desktopNames = [ "labwc" ];
          }
        }"
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # a session needs a seat, from seatd or elogind
    assertions = [
      {
        assertion = (config.services.seatd.enable or false) || (config.services.elogind.enable or false);
        message = ''
          services.autologin starts a session, which needs a seat manager. Enable
          services.seatd or services.elogind.
        '';
      }
    ];

    security.pam.services.autologin = {
      text = ''
        # Account management.
        account required pam_unix.so # unix (order 10900)

        # Authentication management.
        auth optional pam_unix.so likeauth nullok # unix-early (order 11500)
        auth sufficient pam_unix.so likeauth nullok try_first_pass # unix (order 12800)
        auth required pam_deny.so # deny (order 13600)

        # Password management.
        password sufficient pam_unix.so nullok yescrypt # unix (order 10200)

        # Session management.
        session required pam_env.so conffile=/etc/security/pam_env.conf readenv=0 # env (order 10100)
        session required pam_unix.so # unix (order 10200)
        session required pam_loginuid.so # loginuid (order 10300)
        session required ${pkgs.util-linux.lastlog}/lib/security/pam_lastlog2.so silent # lastlog (order 10700)

        session required pam_limits.so conf=/etc/security/limits.conf
        ${config.providers.session.pam}
      '';
    };

  };
}
