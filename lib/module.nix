# Gives every module in the evaluation the harmonix library as its `hlib` argument. Each module
# modules/default.nix exposes imports this; its key makes the definition happen once.
{
  lib,
  pkgs,
  config,
  ...
}:
{
  key = "harmonix/hlib";
  _module.args.hlib = import ./. { inherit lib pkgs config; };
}
