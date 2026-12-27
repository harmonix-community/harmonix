let
  hlibModule = ../lib/module.nix;

  # The module at `path`, bringing ../lib/module.nix with it, so a consumer need not supply
  # `hlib`. It is the module itself with the same key and file, not a wrapper: no extra import
  # level, so merge order does not change.
  exposed =
    path:
    let
      module = import path;
      located =
        m:
        m
        // {
          key = toString path;
          _file = toString path;
          imports = m.imports or [ ] ++ [ hlibModule ];
        };
    in
    if builtins.isFunction module then
      {
        __functionArgs = builtins.functionArgs module;
        __functor = _: args: located (module args);
      }
    else
      located module;

  programModules = builtins.mapAttrs (dir: _: exposed ./programs/${dir}) (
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

  serviceModules = builtins.mapAttrs (dir: _: exposed ./services/${dir}) (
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
  default = {
    imports = [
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
    ++ [ hlibModule ];
  };
}
// programModules
// serviceModules
// {
  # alternative providers.services implementations; each is selected by its own `enable`.
  # sinit, nxinit, runit-init and s6-linux-init are providers.init implementations, and bring
  # harmonix-rc with them.
  dinit = exposed ./init/dinit;
  s6-rc = exposed ./init/s6-rc;
  runit = exposed ./init/runit;
  nxinit = exposed ./init/nxinit;
  sinit = exposed ./init/sinit;
  runit-init = exposed ./init/runit-init;
  s6-linux-init = exposed ./init/s6-linux-init;
  perp = exposed ./init/perp;
  harmonix-rc = exposed ./init/harmonix-rc;
  openrc = exposed ./init/openrc;
  systemd = exposed ./init/systemd;

  # hardware

  # nixos-facter; setting `reportPath` enables it
  facter = exposed ./hardware/facter;

  # firmware blobs, for machines without a facter report (facter imports this itself)
  firmware = exposed ./hardware/all-firmware.nix;

  # the cpu frequency governor
  power-management = exposed ./system/power-management.nix;

  # virtualisation

  android = exposed ./virtualisation/android.nix;
}
