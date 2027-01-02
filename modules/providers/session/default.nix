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

          options.holdRuntimeDir = lib.mkOption {
            type = with lib.types; nullOr package;
            default = null;
            description = ''
              `<this> <uid> 1`, as root, keeps the user's runtime directory from being removed
              with their last session, and `<this> <uid> -1` ends that, removing it if it is
              due. Null where the manager has no such thing.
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
      description = ''
        The session lines every login service puts in its PAM session stack.

        Put them after `pam_env`, `pam_loginuid` and `pam_limits`: the user's service manager
        ({option}`providers.services.users`) starts here, and takes the environment and the limits
        set so far.
      '';
      default = lib.concatLines (
        [ impl.pam ]
        ++ lib.optional hlib.emulation.sessionCgroups "session optional pam_exec.so quiet ${hlib.emulation.sessionCgroup}"
        ++ lib.optional (config.providers.services.user.pam != "") config.providers.services.user.pam
      );
      defaultText = lib.literalMD ''
        the backend's lines, harmonix's cgroup step, then the start of the user's service manager
      '';
    };
  };

  config = {
    providers.session.implementations.none = {
      pam = "session optional ${pkgs.pam_rundir}/lib/security/pam_rundir.so";
      cgroup = "none";
      # pam_rundir counts sessions in a file it locks, and removes the directory at 0
      holdRuntimeDir = hlib.shell.write "hold-runtime-dir" ''
        count=/run/user/.$1
        (
          ${lib.getExe' pkgs.busybox "flock"} 8
          n=$(${lib.getExe' pkgs.busybox "cat"} "$count")
          case $n in
            "" | *[!0-9]*) exit ;;
          esac
          n=$((n + $2))
          [ "$n" -ge 0 ] || n=0
          printf %s "$n" > "$count"
          [ "$n" -gt 0 ] || ${lib.getExe' pkgs.busybox "rm"} -rf "/run/user/$1"
        ) 8<> "$count"
      '';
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
