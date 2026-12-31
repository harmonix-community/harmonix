# hlib.shell, for scripts a test builds outside a node's modules, where hlib is not an
# argument. Its shell is programs.sh.package's default.
{ pkgs, lib }:
(import ../../lib {
  inherit lib pkgs;
  config.programs.sh.package = pkgs.dash;
}).shell
