{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.providers.session;
in
{
  options.providers.session = {
    backend = lib.mkOption {
      type = lib.types.enum [ "none" ];
      default = "none";
      description = ''
        The session manager: it registers each login's session and gives it its runtime
        directory. `none` is harmonix's own, with `pam_rundir`.

        Each session's cgroup holds `session`, the login and what it starts, and `delegated`,
        owned by the user, where their units go. Without a manager it is
        `user/session-<pid>`, removed at logout.
      '';
    };

    pamModule = lib.mkOption {
      type = lib.types.str;
      default = "${pkgs.pam_rundir}/lib/security/pam_rundir.so";
      defaultText = lib.literalExpression ''"''${pkgs.pam_rundir}/lib/security/pam_rundir.so"'';
      internal = true;
      description = "The backend's PAM session module.";
    };

    cgroup = lib.mkOption {
      type = lib.types.enum [
        "none"
        "made"
        "laid-out"
      ];
      default = "none";
      internal = true;
      description = ''
        What the backend does with a session's cgroup: `none`, harmonix makes it; `made`, the
        backend makes it and harmonix lays it out; `laid-out`, the backend makes it and lays it
        out.
      '';
    };

    pam = lib.mkOption {
      type = lib.types.lines;
      readOnly = true;
      description = ''
        The session lines every login service puts in its PAM session stack.

        Put them after `pam_env`, `pam_loginuid` and `pam_limits`: the user's service manager
        ({option}`providers.services.users`) starts here, and takes the environment and the limits
        set so far. The user's `sessionVariables` are set here too, and may refer to them.
      '';
      default = lib.concatLines (
        [ "session optional ${cfg.pamModule}" ]
        ++ lib.optional (config.providers.services.user.pam != "") config.providers.services.user.pam
      );
      defaultText = lib.literalMD ''
        the backend's line, then harmonix's
      '';
    };
  };
}
