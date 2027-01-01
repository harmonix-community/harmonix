# where a real login's session lands, with each session manager and with none
{ lib, mkTest, ... }:
lib.genAttrs [ "none" "elogind" "sessiond" ] (
  manager: mkTest (import ./session.nix { inherit manager; })
)
