# The harmonix library, which every module receives as `hlib`: ./module.nix builds it once per
# evaluation from the module system's `lib` and `pkgs`.
{
  lib,
  # the system's package set, for the helpers that build; null where only the pure part is used
  pkgs ? null,
}:
let
  hlib = {
    # harmonix's own packages, built once per evaluation
    packages = {
      harmonix = pkgs.callPackage ../pkgs/harmonix { };
      openrc = pkgs.callPackage ../pkgs/openrc { };
      perp = pkgs.callPackage ../pkgs/perp { };
      s6 = pkgs.callPackage ../pkgs/s6 { };
    };

    readiness = import ./readiness.nix { inherit pkgs lib hlib; };
    shutdown = import ./shutdown.nix { inherit pkgs lib; };
    s6Emulation = import ./s6-emulation.nix { inherit pkgs lib; };

    # A providers.services unit's (or tmpfiles rule's) kind: the one attribute of its `type`.
    kindOf = unit: lib.head (lib.attrNames unit.type);
    variantOf = unit: unit.type.${hlib.kindOf unit};
    # a service's readiness kind
    readinessOf = unit: lib.head (lib.attrNames (hlib.variantOf unit).readiness);
    # the `waitFor` kind of a service that waits for one, else null
    waitKindOf =
      unit:
      if hlib.kindOf unit == "service" && hlib.readinessOf unit == "waitFor" then
        lib.head (lib.attrNames (hlib.variantOf unit).readiness.waitFor)
      else
        null;

    # the standard early filesystems, as `providers.services.initPaths` entries
    initPaths = config: import ./init-paths.nix { inherit config; };
    # what an init that mounts nothing needs beyond providers.services' own /sys, /dev and /run
    bareInitPaths =
      config:
      lib.getAttrs [
        "/sys/fs/cgroup"
        "/dev/pts"
        "/dev/shm"
        "/dev/mqueue"
      ] (hlib.initPaths config);

    # Initrd units for a backend that runs commands through a shell. `path` is cleared: the
    # initramfs has no store paths for it, and its packages are on the initramfs PATH. A oneshot
    # that fails execs `failureCommand`, or with `hold` runs it and then waits forever.
    initrdUnits =
      {
        failureCommand,
        hold ? false,
      }:
      lib.mapAttrs (
        name: unit:
        let
          failure = "${failureCommand} ${lib.escapeShellArg "${name} failed"}";
        in
        unit
        // {
          path = [ ];
        }
        // lib.optionalAttrs (hlib.kindOf unit == "oneshot") {
          type.oneshot = unit.type.oneshot // {
            command = toString (
              pkgs.writeScript "${name}-or-rescue" (
                ''
                  #!/bin/sh
                  (
                  ${unit.type.oneshot.command}
                ''
                + (
                  if hold then
                    ''
                      ) && exit
                      ${failure}
                      while :; do sleep 3600; done
                    ''
                  else
                    ''
                      ) || exec ${failure}
                    ''
                )
              )
            );
          };
        }
      );

    # A backend's `userSupervisor.enable` and `.users` options. `supervisor` is what each user's
    # session starts, e.g. "a `perpd`". `enableNote` and `usersNote` end the descriptions.
    userSupervisorOptions =
      backend:
      {
        supervisor,
        enableNote ? "Works with any PID 1, independent of {option}`init.${backend}.enable`.",
        usersNote ? "",
      }:
      {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          example = true;
          description = ''
            Whether ${supervisor} started by each user's session supervises that user's units.
            Sets {option}`providers.services.user.backend` to `${backend}` by default.

            ${enableNote}
          '';
        };
        users = lib.mkOption {
          type = with lib.types; listOf str;
          default = [ ];
          example = [ "alice" ];
          description = ''
            Users whose units ${supervisor} started by their session supervises, whatever
            {option}`providers.services.user.backend` is. Sets their
            {option}`providers.services.users.<name>.backend`, which gives each a tree.
          ''
          + lib.optionalString (usersNote != "") "\n${usersNote}\n";
        };
      };

    types = {
      # a package's main program, a path or a command string, as a string
      program =
        lib.types.coercedTo (
          lib.types.package
          // {
            # require mainProgram for this conversion
            check = v: v.type or null == "derivation" && v ? meta.mainProgram;
          }
        ) lib.getExe (with lib.types; coercedTo path (x: "${x}") str)
        // {
          description = "main program, path or command";
          descriptionClass = "conjunction";
        };
    };

    # A directory with one file per unit holding its switch fingerprint, for a backend to compare
    # against on the next switch. `local` builds it with runCommandLocal.
    fingerprintDir =
      {
        name,
        fingerprints,
        local ? false,
      }:
      (if local then pkgs.runCommandLocal else pkgs.runCommand) name { } (
        ''
          mkdir -p $out
        ''
        + lib.concatStrings (
          lib.mapAttrsToList (name: fp: "printf '%s' ${lib.escapeShellArg fp} > $out/${name}\n") fingerprints
        )
      );

    # where a user's service tree keeps its state
    userRoot = user: "/run/user-services/${user}";

    # A oneshot per user in `users` that creates their userRoot as root at boot and gives it to
    # them. `what` names the directory in the unit's description.
    userRootUnits =
      what: users:
      lib.mapAttrs' (
        user: _:
        lib.nameValuePair "user-services-dir--${user}" {
          description = "${what} for ${user}";
          requires = [ "tmpfiles-setup" ];
          type.oneshot.command = pkgs.writeShellScript "user-services-dir-${user}" ''
            ${lib.getExe' pkgs.coreutils "mkdir"} -p ${hlib.userRoot user}
            ${lib.getExe' pkgs.coreutils "chown"} ${user} ${hlib.userRoot user}
          '';
        }
      ) users;

    # a mount point as a name for units and finit conditions: "/" is "root", "/a/b" is "a-b"
    escapePath =
      s: if s == "/" then "root" else lib.replaceStrings [ "/" ] [ "-" ] (lib.removePrefix "/" s);

    # a shell package as its path under /run/current-system/sw; a path as it is
    toShellPath =
      shell:
      if lib.types.shellPackage.check shell then
        "/run/current-system/sw${shell.shellPath}"
      else if lib.types.package.check shell then
        throw "${shell} is not a shell package"
      else
        shell;

    # For lib.toposort: whether filesystem `a` mounts before `b`, because `b`'s mount point,
    # device or dependencies are under `a`'s mount point. From nixpkgs.
    fsBefore =
      a: b:
      let
        # a trailing slash, so mount point "/aaa" is no prefix of device "/aaaa"
        normalisePath = path: "${path}${lib.optionalString (!(lib.hasSuffix "/" path)) "/"}";
        normalise =
          mount:
          mount
          // {
            device = normalisePath (toString mount.device);
            mountPoint = normalisePath mount.mountPoint;
            depends = map normalisePath mount.depends;
          };
        a' = normalise a;
        b' = normalise b;
      in
      lib.hasPrefix a'.mountPoint b'.device
      || lib.hasPrefix a'.mountPoint b'.mountPoint
      || lib.any (lib.hasPrefix a'.mountPoint) b'.depends;

    # A service's `user` and `group` options, defaulting to `account`; `service` names it in their
    # descriptions.
    accountOptions = service: account: {
      user = hlib.accountOption "user" service account;
      group = hlib.accountOption "group" service account;
    };
    accountOption =
      kind: service: account:
      lib.mkOption {
        type = lib.types.str;
        default = account;
        description = ''
          ${
            lib.toUpper (lib.substring 0 1 kind)
          }${lib.substring 1 (-1) kind} account under which `${service}` runs.

          ::: {.note}
          If left as the default value this ${kind} will automatically be created
          on system activation, otherwise you are responsible for
          ensuring the ${kind} exists before the `${service}` service starts.
          :::
        '';
      };

    # `users` entries for a service's account: its user and group, each only if `cfg` leaves it
    # at `account`. `user` and `group` add attributes to them.
    accountFor =
      account: cfg:
      {
        user ? { },
        group ? { },
      }:
      {
        users = lib.mkIf (cfg.user == account) {
          ${account} = {
            inherit (cfg) group;
          }
          // user;
        };
        groups = lib.mkIf (cfg.group == account) { ${account} = group; };
      };

    # A service's state directory option, defaulting to `default`. `service` names it in the
    # description; `createdOn` is when the default is created: "system" or "service" activation.
    stateDirOption =
      service: default: createdOn:
      lib.mkOption {
        type = lib.types.path;
        inherit default;
        description = ''
          The directory used to store all `${service}` data.

          ::: {.note}
          If left as the default value this directory will automatically be created on
          ${createdOn} activation, otherwise you are responsible for ensuring the directory exists
          with appropriate ownership and permissions before the `${service}` service starts.
          :::
        '';
      };

    # A module's generated config file, as an internal option, so its units can name the file
    # they read (a change then restarts them) without reading it back from `environment.etc`.
    configFileOption =
      file:
      lib.mkOption {
        type = lib.types.raw;
        internal = true;
        readOnly = true;
        default = file;
        description = "Generated by this module, named by its units.";
      };

    # a service's `extraGroups`: groups polkit lets use it without asking
    polkitGroupsOption = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      example = lib.literalExpression "[ config.services.seatd.group ]";
      description = ''
        A list of groups to _unconditionally_ grant access, via `polkit`, to this services offerings. Useful
        on systems without `(e)logind`. See [Using polkit with seatd](https://wiki.alpinelinux.org/wiki/Polkit#Using_polkit_with_seatd)
        for additional details.
      '';
    };

    # The polkit rule granting `groups` every action whose id starts with `prefix`; "" for no
    # groups. Pairs with polkitGroupsOption.
    polkitGroupsRule =
      prefix: groups:
      lib.optionalString (groups != [ ]) ''
        polkit.addRule(function(action, subject) {
          if (action.id.startsWith("${prefix}")) {
            var groups = ${builtins.toJSON groups};

            if (groups.some(function(group) {
              return subject.isInGroup(group);
            })) {
              return polkit.Result.YES;
            }
          }

          return polkit.Result.NOT_HANDLED;
        });
      '';

    # The PAM session line that gives a login its runtime directory, from whichever of sessiond,
    # elogind or seatd is on; "" for none.
    pamRundirSession =
      config:
      if config.services.sessiond.enable then
        "session optional ${config.services.sessiond.package}/lib/security/pam_sessiond.so"
      else if config.services.elogind.enable then
        "session optional ${pkgs.elogind}/lib/security/pam_elogind.so"
      else if config.services.seatd.enable then
        "session optional ${pkgs.pam_rundir}/lib/security/pam_rundir.so"
      else
        "";

    # *arr settings (radarr, sonarr) as their environment variables: `PREFIX__SECTION__KEY`
    servarrEnv =
      prefix: settings:
      lib.listToAttrs (
        lib.collect (x: lib.isString x.name or false && lib.isString x.value or false) (
          lib.mapAttrsRecursive (
            path: value:
            lib.optionalAttrs (value != null) {
              name = lib.toUpper "${prefix}__${lib.concatStringsSep "__" path}";
              value = toString (if lib.isBool value then lib.boolToString value else value);
            }
          ) settings
        )
      );
  };
in
hlib
