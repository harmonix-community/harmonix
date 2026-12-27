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

    # A providers.services unit's (or tmpfiles rule's) kind: the one attribute of its `type`.
    kindOf = unit: lib.head (lib.attrNames unit.type);
    variantOf = unit: unit.type.${hlib.kindOf unit};
    # a service's readiness kind
    readinessOf = unit: lib.head (lib.attrNames (hlib.variantOf unit).readiness);
    # the `waitFor` kind of a service that waits for one, else null
    waitKindOf =
      unit:
      if hlib.kindOf unit == "service" && hlib.readinessOf unit == "waitFor" then
        lib.head (lib.attrNames (hlib.variantOf unit).readiness.waitFor)
      else
        null;

    # where a user's service tree keeps its state
    userRoot = user: "/run/user-services/${user}";

    # A oneshot per user in `users` that creates their userRoot as root at boot and gives it to
    # them. `what` names the directory in the unit's description.
    userRootUnits =
      pkgs: what: users:
      lib.mapAttrs' (
        user: _:
        lib.nameValuePair "user-services-dir--${user}" {
          description = "${what} for ${user}";
          requires = [ "tmpfiles-setup" ];
          type.oneshot.command = pkgs.writeShellScript "user-services-dir-${user}" ''
            ${lib.getExe' pkgs.coreutils "mkdir"} -p ${hlib.userRoot user}
            ${lib.getExe' pkgs.coreutils "chown"} ${user} ${hlib.userRoot user}
          '';
        }
      ) users;

    # a mount point as a name for units and finit conditions: "/" is "root", "/a/b" is "a-b"
    escapePath =
      s: if s == "/" then "root" else lib.replaceStrings [ "/" ] [ "-" ] (lib.removePrefix "/" s);

    # a shell package as its path under /run/current-system/sw; a path as it is
    toShellPath =
      shell:
      if lib.types.shellPackage.check shell then
        "/run/current-system/sw${shell.shellPath}"
      else if lib.types.package.check shell then
        throw "${shell} is not a shell package"
      else
        shell;

    # For lib.toposort: whether filesystem `a` mounts before `b`, because `b`'s mount point,
    # device or dependencies are under `a`'s mount point. From nixpkgs.
    fsBefore =
      a: b:
      let
        # a trailing slash, so mount point "/aaa" is no prefix of device "/aaaa"
        normalisePath = path: "${path}${lib.optionalString (!(lib.hasSuffix "/" path)) "/"}";
        normalise =
          mount:
          mount
          // {
            device = normalisePath (toString mount.device);
            mountPoint = normalisePath mount.mountPoint;
            depends = map normalisePath mount.depends;
          };
        a' = normalise a;
        b' = normalise b;
      in
      lib.hasPrefix a'.mountPoint b'.device
      || lib.hasPrefix a'.mountPoint b'.mountPoint
      || lib.any (lib.hasPrefix a'.mountPoint) b'.depends;

    # *arr settings (radarr, sonarr) as their environment variables: `PREFIX__SECTION__KEY`
    servarrEnv =
      prefix: settings:
      lib.listToAttrs (
        lib.collect (x: lib.isString x.name or false && lib.isString x.value or false) (
          lib.mapAttrsRecursive (
            path: value:
            lib.optionalAttrs (value != null) {
              name = lib.toUpper "${prefix}__${lib.concatStringsSep "__" path}";
              value = toString (if lib.isBool value then lib.boolToString value else value);
            }
          ) settings
        )
      );
  };
in
hlib
