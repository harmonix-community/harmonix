# Makes the nix store read-only, as a providers.services unit.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  coreutils = config.programs.coreutils.package;
  inherit (pkgs) util-linux;
in
{
  config = {
    providers.services.units.remount-nix-store = {
      description = "remount the nix store in read only mode";

      # no requires: the store is mounted before any unit runs

      type.oneshot.command = pkgs.writeScript "remount-nix-store" ''
        #!${lib.getExe pkgs.dash}

        # The group is nixbld's gid, as users may not exist yet. Quiet, so a read-only store
        # such as squashfs is not an error.
        ${coreutils}/bin/chown -f 0:30000 /nix/store
        ${coreutils}/bin/chmod -f 1775 /nix/store

        if ! ${util-linux}/bin/findmnt -n -O ro /nix/store >/dev/null; then
          # a store that cannot be made read-only should not stop the boot
          if ! ${util-linux}/bin/mount --bind /nix/store /nix/store ||
            ! ${util-linux}/bin/mount -o remount,ro,bind /nix/store; then
            echo "remount-nix-store: could not make /nix/store read-only; continuing" >&2
          fi
        fi
      '';
    };
  };
}
