{
  lib,
  rustPlatform,
  pkgsStatic,
}:
# The harmonix binaries, one package per crate in crates/. Static, so they need no closure: they
# run as PID 1, before anything is mounted, or in early units. musl, since nixpkgs has no static
# glibc. VM tests (tests/providers) cover them, since PID 1 cannot run in the build sandbox.
let
  crate =
    dir:
    {
      dynamic ? false,
      doCheck ? false,
    }:
    let
      toml = lib.importTOML ./crates/${dir}/Cargo.toml;
      inherit (toml.package) name description;
    in
    (if dynamic then rustPlatform else pkgsStatic.rustPlatform).buildRustPackage {
      pname = name;
      inherit ((lib.importTOML ./Cargo.toml).workspace.package) version;

      src = lib.fileset.toSource {
        root = ./.;
        fileset = lib.fileset.unions [
          ./Cargo.toml
          ./Cargo.lock
          ./crates
        ];
      };
      cargoLock.lockFile = ./Cargo.lock;
      cargoBuildFlags = [ "--package=${name}" ];
      cargoTestFlags = [ "--package=${name}" ];
      inherit doCheck;

      # `--strip-all`: 634k to 463k for harmonix-init. Nothing reads the symbols, since panics abort.
      stripAllList = [ "bin" ];

      meta = {
        inherit description;
        license = lib.licenses.mit;
        platforms = lib.platforms.linux;
        mainProgram = (lib.head (toml.bin or [ { inherit name; } ])).name;
      };
    };
in
{
  # dynamic, so `getpwuid` uses NSS; it only runs on a booted machine
  harmonix-ctl = crate "ctl" {
    dynamic = true;
    doCheck = true;
  };
  harmonix-init = crate "init" { };
  harmonix-initrd = crate "initrd" { };
  harmonix-power = crate "power" { };
  harmonix-rc = crate "rc" { };
  harmonix-session = crate "session" { doCheck = true; };
  harmonix-wait = crate "wait" { };
}
