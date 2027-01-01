{
  config,
  lib,
  pkgs,
  hlib,
  ...
}:
let
  cfg = config.providers.session;
  impl = cfg.implementations.${cfg.backend};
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

    implementations = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options.pam = lib.mkOption {
            type = lib.types.lines;
            description = "The manager's PAM session lines.";
          };

          options.cgroup = lib.mkOption {
            type = lib.types.enum [
              "none"
              "made"
              "laid-out"
            ];
            description = ''
              What the manager does with a session's cgroup: `none`, harmonix makes it; `made`,
              the manager makes it and harmonix lays it out; `laid-out`, the manager makes it and
              lays it out.
            '';
          };
        }
      );
      default = { };
      internal = true;
      description = "Each session backend, by name. For implementations.";
    };

    pam = lib.mkOption {
      type = lib.types.lines;
      readOnly = true;
      description = "The session lines every login service puts in its PAM session stack.";
      default = lib.concatLines (
        [ impl.pam ]
        ++ lib.optional hlib.emulation.sessionCgroups "session optional pam_exec.so quiet ${hlib.emulation.sessionCgroup}"
      );
      defaultText = lib.literalMD "the backend's lines, then harmonix's cgroup step";
    };
  };

  config = {
    providers.session.implementations.none = {
      pam = "session optional ${pkgs.pam_rundir}/lib/security/pam_rundir.so";
      cgroup = "none";
    };

    # what PAM runs at login, for logins that do not go through PAM:
    # `harmonix-session-cgroup <user> <command>...`, as root
    environment.systemPackages = lib.optional hlib.emulation.sessionCgroups (
      pkgs.runCommand "harmonix-session-cgroup" { } ''
        mkdir -p $out/bin
        ln -s ${hlib.emulation.sessionCgroup} $out/bin/harmonix-session-cgroup
      ''
    );
  };
}
