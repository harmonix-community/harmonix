# Option types.
{
  lib,
  ...
}:
{
  # a package's main program, a path or a command string, as a string
  program =
    lib.types.coercedTo (
      lib.types.package
      // {
        # require mainProgram for this conversion
        check = v: v.type or null == "derivation" && v ? meta.mainProgram;
      }
    ) lib.getExe (with lib.types; coercedTo path (x: "${x}") str)
    // {
      description = "main program, path or command";
      descriptionClass = "conjunction";
    };
}
