# finit's configuration files, in libconfuse syntax: finit.conf, and one file per stanza.
{ pkgs, lib }:
let
  # simplified libconfuse format
  libconfuse =
    {
      sections ? [ ],
    }:
    let
      render =
        value:
        if lib.isBool value then
          lib.boolToString value
        else if lib.isString value then
          ''"${lib.escape [ "\\" ''"'' ] value}"''
        else if lib.isInt value || lib.isFloat value then
          toString value
        else if lib.isList value then
          "{ ${lib.concatMapStringsSep ", " render value} }"
        else
          throw "libconfuse: cannot render value of type ${builtins.typeOf value}";

      renderBlock =
        indent: header: body:
        let
          inner = renderAttrs "${indent}  " body;
        in
        if inner == "" then "${indent}${header} { }" else "${indent}${header} {\n${inner}\n${indent}}";

      renderAttr =
        indent: name: value:
        if lib.isAttrs value && !lib.isDerivation value then
          if lib.elem name sections then
            lib.concatStringsSep "\n" (lib.mapAttrsToList (title: renderBlock indent "${name} ${title}") value)
          else
            renderBlock indent name value
        else
          "${indent}${name} = ${render value}";

      renderAttrs =
        indent: attrs:
        lib.concatStringsSep "\n" (
          lib.mapAttrsToList (renderAttr indent) (lib.filterAttrs (_: v: v != null) attrs)
        );
    in
    {
      type =
        with lib.types;
        let
          valueType =
            nullOr (oneOf [
              bool
              int
              float
              str
              (attrsOf valueType)
              (listOf valueType)
            ])
            // {
              description = "libconfuse value";
            };
        in
        valueType;

      lib = {
        inherit render renderAttr renderAttrs;
      };

      generate = name: value: pkgs.writeText name (renderAttrs "" value + "\n");
    };

  format = libconfuse {
    sections = [
      "cgroup"
      "run"
      "service"
      "task"
    ];
  };

  # finit runs each envfile value through wordexp(3) and joins the words with single spaces, so
  # every character outside a safe set is backslash-escaped and the value stays one word
  envFile =
    name: environment:
    let
      safe = lib.stringToCharacters "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-./:=+,@%";
      escape =
        value:
        lib.concatMapStrings (c: if lib.elem c safe then c else "\\${c}") (lib.stringToCharacters value);
    in
    pkgs.writeText name (
      lib.concatStrings (lib.mapAttrsToList (k: v: "${k}=${escape v}\n") environment)
    );

  # `environment` and `path` go into an envfile, `path` ahead of `basePath`. `reload-triggers`
  # becomes a comment, so the file changes with them and finit restarts the stanza.
  stanzaFile =
    basePath: section: name: stanza:
    let
      environment =
        stanza.environment or { }
        // lib.optionalAttrs (stanza.path or [ ] != [ ]) {
          PATH = lib.makeBinPath stanza.path + lib.optionalString (basePath != null) ":${basePath}";
        };
      triggers = stanza.reload-triggers or [ ];
    in
    format.generate "${name}.conf" (
      {
        ${section}.${name} =
          lib.removeAttrs stanza [
            "environment"
            "path"
            "priority"
            "reload-triggers"
          ]
          // lib.optionalAttrs (stanza ? conditions) { conditions = lib.unique stanza.conditions; }
          // lib.optionalAttrs (environment != { }) {
            envfile = toString (envFile "${name}.env" environment);
          };
      }
      // lib.optionalAttrs (triggers != [ ]) {
        "# reload-triggers" = lib.concatStringsSep ", " triggers;
      }
    );

  filesOf =
    basePath: section: fileName:
    lib.mapAttrs' (
      name: stanza: lib.nameValuePair (fileName name stanza) (stanzaFile basePath section name stanza)
    );
in
{
  conf = format.generate "finit.conf";

  # Paths under /etc, mapped to their files. finit runs `run` stanzas in file name order, so
  # each one's `priority` leads its name.
  files =
    {
      services ? { },
      tasks ? { },
      run ? { },
      # finit.conf's PATH: an envfile's PATH replaces it, so a stanza's `path` goes ahead of it
      basePath ? null,
    }:
    filesOf basePath "service" (name: _: "finit.d/${name}.conf") services
    // filesOf basePath "task" (name: _: "finit.d/${name}.conf") tasks
    // filesOf basePath "run" (
      name: stanza: "finit.d/${lib.fixedWidthNumber 4 stanza.priority}-${name}.conf"
    ) run;
}
