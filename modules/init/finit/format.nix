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
          ''"${value}"''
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
      "run"
      "service"
      "task"
    ];
  };

  keyValue = pkgs.formats.keyValue { };

  # `environment` and `path` go into an envfile. `reload-triggers` becomes a comment, so the
  # file changes with them and finit restarts the stanza.
  stanzaFile =
    section: name: stanza:
    let
      environment =
        stanza.environment or { }
        // lib.optionalAttrs (stanza.path or [ ] != [ ]) { PATH = lib.makeBinPath stanza.path; };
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
            envfile = toString (keyValue.generate "${name}.env" environment);
          };
      }
      // lib.optionalAttrs (triggers != [ ]) {
        "# reload-triggers" = lib.concatStringsSep ", " triggers;
      }
    );

  filesOf =
    section: fileName:
    lib.mapAttrs' (
      name: stanza: lib.nameValuePair (fileName name stanza) (stanzaFile section name stanza)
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
    }:
    filesOf "service" (name: _: "finit.d/${name}.conf") services
    // filesOf "task" (name: _: "finit.d/${name}.conf") tasks
    // filesOf "run" (
      name: stanza: "finit.d/${lib.fixedWidthNumber 4 stanza.priority}-${name}.conf"
    ) run;
}
