{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  # not hlib.shell.application: its `set -e` would stop at the first failed entry
  setupEtc = hlib.shell.write "setup-etc" ''
    export PATH=${
      lib.makeBinPath [
        pkgs.busybox
        pkgs.getent
      ]
    }
    ${builtins.readFile ./setup-etc.sh}
  '';

  buildEtc = pkgs.runCommandLocal "etc" { } /* sh */ ''
    makeEtcEntry() {
      src="$1"
      target="$2"
      mode="$3"
      user="$4"
      group="$5"

      if echo "$src" | grep -q "*"; then
        # If the source name contains '*', perform globbing.
        mkdir -p "$out/etc/$target"
        for fn in $src; do
            ln -s "$fn" "$out/etc/$target/"
        done
      else

        mkdir -p "$out/etc/$(dirname "$target")"
        if ! [ -e "$out/etc/$target" ]; then
          ln -s "$src" "$out/etc/$target"
        else
          echo "duplicate entry $target -> $src"
          if [ "$(readlink "$out/etc/$target")" != "$src" ]; then
            echo "mismatched duplicate entry $(readlink "$out/etc/$target") <-> $src"
            ret=1

            continue
          fi
        fi

        if [ "$mode" != "symlink" ]; then
          echo "$mode" > "$out/etc/$target.mode"
          echo "$user" > "$out/etc/$target.uid"
          echo "$group" > "$out/etc/$target.gid"
        fi
      fi
    }

    mkdir -p "$out/etc"
    ${lib.concatMapStringsSep "\n" (
      etcEntry:
      lib.escapeShellArgs [
        "makeEtcEntry"
        # Force local source paths to be added to the store
        "${etcEntry.source}"
        etcEntry.target
        etcEntry.mode
        etcEntry.user
        etcEntry.group
      ]
    ) etc'}
  '';

  etc' = lib.filter (f: f.enable) (lib.attrValues config.environment.etc);
in
{
  options.environment.etc = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        {
          name,
          config,
          options,
          ...
        }:
        {
          options = {
            enable = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = "Whether to create this file in {file}`/etc`.";
            };

            target = lib.mkOption {
              type = lib.types.str;
              description = "Path of the file, relative to {file}`/etc`. Defaults to the attribute name.";
            };

            text = lib.mkOption {
              type = with lib.types; nullOr lines;
              default = null;
              description = "Text of the file.";
            };

            source = lib.mkOption {
              type = lib.types.path;
              description = "Path of the source file.";
            };

            mode = lib.mkOption {
              type = lib.types.str;
              default = "symlink";
              example = "0600";
              description = ''
                How the file is placed in {file}`/etc`:

                - `symlink`: a link through {file}`/etc/static`, which follows the current
                  generation.
                - `direct-symlink`: a link straight to {option}`source`, not through
                  {file}`/etc/static`. For programs that read where the link points, such as
                  {file}`/etc/localtime`, or that watch it, such as finit's stanzas.
                - an octal mode such as `0600`: a copy with that mode, owned by
                  {option}`user` and {option}`group`.
              '';
            };

            uid = lib.mkOption {
              type = lib.types.int;
              default = 0;
              description = "Owner of a copied file, by uid. {option}`user` takes precedence.";
            };

            gid = lib.mkOption {
              type = lib.types.int;
              default = 0;
              description = "Group of a copied file, by gid. {option}`group` takes precedence.";
            };

            user = lib.mkOption {
              type = lib.types.str;
              default = "+${toString config.uid}";
              description = "Owner of a copied file, by name, or `+<uid>`. Ignored for links.";
            };

            group = lib.mkOption {
              type = lib.types.str;
              default = "+${toString config.gid}";
              description = "Group of a copied file, by name, or `+<gid>`. Ignored for links.";
            };

          };

          config = {
            target = lib.mkDefault name;
            source = lib.mkIf (config.text != null) (
              let
                name' = "etc-" + lib.replaceStrings [ "/" ] [ "-" ] name;
              in
              lib.mkDerivedConfig options.text (pkgs.writeText name')
            );
          };
        }
      )
    );
    default = { };
    example = lib.literalExpression ''
      { example-configuration-file =
          { source = "/nix/store/.../etc/dir/file.conf.example";
            mode = "0440";
          };
        "default/useradd".text = "GROUP=100 ...";
      }
    '';
    description = "Files to place in {file}`/etc`.";
  };

  config = {
    assertions = [
      {
        assertion = config.system.activation.enable;
        message = "this etc implementation requires an activatable system";
      }
    ];

    environment.etc.mtab.source = "/proc/mounts";

    # TODO: create an alternative implementation with... https://github.com/Gerg-L/linker
    system.activation.scripts.etc = lib.stringAfter [ "users" ] ''
      echo "setting up /etc..."
      ${setupEtc} ${buildEtc}/etc
    '';
  };
}
