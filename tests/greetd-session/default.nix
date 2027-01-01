# a graphical-style login through greetd, with each session backend
{ lib, mkTest, ... }:
lib.genAttrs [ "none" "elogind" "sessiond" ] (
  backend: mkTest (import ./session.nix { inherit backend; })
)
