# What the providers.services backends share.
{
  lib,
  pkgs,
  config,
  hlib,
  ...
}:
{
  # the standard early filesystems, as `providers.services.initPaths` entries
  initPaths = import ./init-paths.nix { inherit config; };
  # what an init that mounts nothing needs beyond providers.services' own /sys, /dev and /run
  bareInitPaths = lib.getAttrs [
    "/sys/fs/cgroup"
    "/dev/pts"
    "/dev/shm"
    "/dev/mqueue"
  ] hlib.backends.initPaths;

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
      // lib.optionalAttrs (hlib.units.kindOf unit == "oneshot") {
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

  # a user's trees, in the order a session starts them; see providers.services.users
  userScopes = [
    "login"
    "graphical"
  ];

  # where a user's service trees keep their state, each in a directory named for its scope
  userRoot = user: "/run/user-services/${user}";

  # A oneshot per user in `users` that creates their userRoot, and each tree's directory in it,
  # as root at boot and gives them to the user. `what` names them in the unit's description.
  userRootUnits =
    what: users:
    lib.mapAttrs' (
      user: _:
      lib.nameValuePair "user-services-dir--${user}" {
        description = "${what} for ${user}";
        requires = [ "tmpfiles-setup" ];
        type.oneshot.command = hlib.shell.write "user-services-dir-${user}" ''
          root=${hlib.backends.userRoot user}
          for dir in "$root" ${
            lib.concatMapStringsSep " " (scope: ''"$root"/${scope}'') hlib.backends.userScopes
          }; do
            ${lib.getExe' pkgs.busybox "mkdir"} -p "$dir"
            ${lib.getExe' pkgs.busybox "chown"} ${user} "$dir"
          done
        '';
      }
    ) users;

  # The store paths that `strings` name, and those that the text files among them name, as
  # initrd contents. make-initrd-ng copies only what it is given and the libraries of ELF
  # files, so a command naming a store path would otherwise find nothing there.
  contentsOf =
    name: strings:
    let
      found =
        pkgs.runCommand "initrd-${name}-paths"
          {
            text = lib.concatStringsSep "\n" strings;
            passAsFile = [ "text" ];
          }
          ''
            mkdir $out
            pattern='${builtins.storeDir}/[a-z0-9]{32}-[A-Za-z0-9+._?=-]+(/[A-Za-z0-9+._?=@%-]+)*'

            grep -ohE "$pattern" "$textPath" | sort -u > queue
            : > seen

            # text files may name more paths; follow them until nothing new turns up
            while [ -s queue ]; do
              sort -u queue seen -o seen.new
              : > next
              while read -r p; do
                grep -qxF "$p" seen && continue
                if [ -f "$p" ] && grep -Iq . "$p"; then
                  grep -ohE "$pattern" "$p" >> next || true
                fi
              done < queue
              mv seen.new seen
              sort -u next | grep -vxFf seen > queue || true
            done

            i=0
            while read -r p; do
              # a match may run past the path into its argument, e.g. `/nix/store/…-x/bin/y:`
              while [ ! -e "$p" ] && [ "$p" != "''${p%/*}" ]; do p=''${p%/*}; done
              [ -e "$p" ] || continue
              ln -s "$p" "$out/$i"
              i=$((i + 1))
            done < seen
          '';
    in
    [ { source = found; } ];
}
