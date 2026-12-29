# Paths and mounts.
{
  lib,
  ...
}:
{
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
}
