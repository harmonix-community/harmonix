# The harmonix library, which every module receives as `hlib`. modules/default.nix builds it once
# per evaluation from the module system's `lib`.
{ lib }:
let
  hlib = {
    # A module file is `{ hlib }: <module>`: `load` gives it this library. The result stands where
    # the plain path would, with the same `_file` and `key`, so merge order does not change, a file
    # imported twice loads once, and `disabledModules` finds it. Anything but a path passes through,
    # so `imports = map hlib.load [ ... ]` can hold both.
    load =
      path:
      if builtins.isPath path then
        let
          module = import path { inherit hlib; };
          located =
            m:
            m
            // {
              _file = toString path;
              key = toString path;
            };
        in
        if lib.isFunction module then
          lib.setFunctionArgs (args: located (module args)) (lib.functionArgs module)
        else
          located module
      else
        path;
  };
in
hlib
