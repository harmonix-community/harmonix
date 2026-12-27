let
  hlibFor = lib: import ../lib { inherit lib; };

  # The module at `path`, given the harmonix library built from the caller's `lib`. It takes the
  # arguments the module takes, so it stands where the plain path did and merge order is unchanged.
  withHlib =
    path:
    let
      module = import path { hlib = null; };
    in
    {
      __functionArgs = (if builtins.isFunction module then builtins.functionArgs module else { }) // {
        lib = false;
      };
      __functor =
        _: args:
        let
          loaded = (hlibFor args.lib).load path;
        in
        if builtins.isAttrs loaded && loaded ? __functor then loaded args else loaded;
    };

  programModules = builtins.mapAttrs (dir: _: withHlib ./programs/${dir}) (
    builtins.removeAttrs (builtins.readDir ./programs) [
      "README.md"

      # required modules - included by default
      "coreutils"
      "modprobe"
      "resolvconf"
      "sh"
      "shadow"

      # deprecated, remove at some point
      "openresolv"
    ]
  );

  serviceModules = builtins.mapAttrs (dir: _: withHlib ./services/${dir}) (
    builtins.removeAttrs (builtins.readDir ./services) [
      "README.md"

      # required modules - included by default
      "dbus"
      "elogind"
      "seatd"
      "sessiond"
    ]
  );

  providerModules = builtins.map (value: ./providers/${value}) (
    builtins.attrNames (builtins.removeAttrs (builtins.readDir ./providers) [ "README.md" ])
  );
in
{
  default =
    { lib, ... }:
    {
      imports = map (hlibFor lib).load (
        [
          ./boot
          ./environment
          ./filesystems

          # out of order on purpose: list options (environment.etc, PATH) keep merge order, so
          # moving it changes store paths
          ./init/finit

          ./fonts
          ./hardware
          ./i18n
          ./image
          ./lib
          ./misc
          ./networking
          ./nixos
          ./nixpkgs
          ./programs/coreutils
          ./programs/modprobe
          ./programs/plymouth/default-import-shim.nix
          ./programs/resolvconf
          ./programs/sh
          ./programs/shadow
          ./security
          ./services/dbus
          ./services/elogind
          ./services/seatd
          ./services/sessiond
          ./system/activation
          ./system/activation/specialisation.nix
          ./system/activation/switchable-system.nix
          ./system/nixos-compat.nix
          ./time
          ./users
          ./virtualisation/build-vm.nix
          ./xdg
        ]
        ++ providerModules
      );
    };
}
// programModules
// serviceModules
// {
  # alternative providers.services implementations; each is selected by its own `enable`.
  # sinit, nxinit, runit-init and s6-linux-init are providers.init implementations, and bring
  # harmonix-rc with them.
  dinit = withHlib ./init/dinit;
  s6-rc = withHlib ./init/s6-rc;
  runit = withHlib ./init/runit;
  nxinit = withHlib ./init/nxinit;
  sinit = withHlib ./init/sinit;
  runit-init = withHlib ./init/runit-init;
  s6-linux-init = withHlib ./init/s6-linux-init;
  perp = withHlib ./init/perp;
  harmonix-rc = withHlib ./init/harmonix-rc;
  openrc = withHlib ./init/openrc;
  systemd = withHlib ./init/systemd;

  # hardware

  # nixos-facter; setting `reportPath` enables it
  facter = withHlib ./hardware/facter;

  # firmware blobs, for machines without a facter report (facter imports this itself)
  firmware = withHlib ./hardware/all-firmware.nix;

  # the cpu frequency governor
  power-management = withHlib ./system/power-management.nix;

  # virtualisation

  android = withHlib ./virtualisation/android.nix;
}
