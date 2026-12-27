{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.ollama;

  format = pkgs.formats.keyValue { };
in
{
  imports = [ ./providers.services.nix ];

  options.services.ollama = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [ollama](${pkgs.ollama.meta.homepage}) as a system service.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.ollama;
      defaultText = lib.literalExpression "pkgs.ollama";
      example = lib.literalExpression "pkgs.ollama-vulkan";
      description = ''
        The package to use for `ollama`.
      '';
    };

    debug = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable debug logging.
      '';
    };

    inherit (hlib.options.accountOptions "ollama" "ollama") user group;

    stateDir = hlib.options.stateDirOption "ollama" "/var/lib/ollama" "service";

    settings = lib.mkOption {
      type = lib.types.submodule {
        freeformType = format.type;

        options = {
          OLLAMA_HOST = lib.mkOption {
            type = lib.types.str;
            default = "127.0.0.1:11434";
            description = ''
              The address and port to listen on.
            '';
          };

          OLLAMA_MODELS = lib.mkOption {
            type = lib.types.str;
            default = "${cfg.stateDir}/models";
            defaultText = lib.literalExpression ''"''${config.services.ollama.stateDir}/models"'';
            description = ''
              The directory to store models in.
            '';
          };
        };
      };
      default = { };
      description = ''
        `ollama` configuration. See [upstream documentation](https://docs.ollama.com/faq)
        for additional details.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    services.ollama.settings = lib.optionalAttrs cfg.debug {
      OLLAMA_DEBUG = 1;
    };

    environment.systemPackages = [ cfg.package ];

    users = hlib.services.accountFor "ollama" cfg {
      user = {
        isSystemUser = true;
        home = cfg.stateDir;
      };
    };
  };
}
