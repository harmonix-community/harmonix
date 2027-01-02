# a user's service manager over real logins: on every backend that supervises users, and with
# every session manager
{
  pkgs,
  lib,
  mkTest,
  ...
}:
let
  test =
    backend: manager:
    mkTest (
      import ./login.nix {
        inherit
          pkgs
          lib
          backend
          manager
          ;
      }
    );
in
lib.genAttrs [
  "dinit"
  "openrc"
  "perp"
  "runit"
  "s6-rc"
  "sinit"
  "systemd"
] (backend: test backend "none")
// {
  elogind = test "runit" "elogind";
  sessiond = test "runit" "sessiond";
}
