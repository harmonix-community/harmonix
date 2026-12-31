# The harmonix library, which every module receives as `hlib`: ./module.nix builds it once per
# evaluation from the module system's `lib`, `pkgs` and `config`. Each namespace is a file here.
{
  lib,
  # null where only the pure parts are used
  pkgs ? null,
  config ? null,
}:
let
  load =
    file:
    import file {
      inherit
        lib
        pkgs
        config
        hlib
        ;
    };

  hlib = {
    # harmonix's own packages, built once per evaluation
    packages = {
      harmonix = pkgs.callPackage ../pkgs/harmonix { };
      openrc = pkgs.callPackage ../pkgs/openrc { };
      perp = pkgs.callPackage ../pkgs/perp { };
      s6 = pkgs.callPackage ../pkgs/s6 { };
    };

    backends = load ./backends.nix;
    devices = load ./devices.nix;
    emulation = load ./emulation.nix;
    fs = load ./fs.nix;
    hosted = load ./hosted.nix;
    options = load ./options.nix;
    readiness = load ./readiness.nix;
    s6Emulation = load ./s6-emulation.nix;
    services = load ./services.nix;
    shell = load ./shell.nix;
    shutdown = load ./shutdown.nix;
    types = load ./types.nix;
    units = load ./units.nix;
  };
in
hlib
