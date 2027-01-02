# Which graphical sessions a machine has. Window managers and compositors register theirs, and
# anything that only makes sense beside one asks `enable`.
{ config, lib, ... }:
let
  cfg = config.providers.graphical;
in
{
  options.providers.graphical = {
    sessions = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options.type = lib.mkOption {
            type = lib.types.enum [
              "wayland"
              "x11"
            ];
            description = ''
              The display the session provides. A `wayland` session has one once its compositor
              creates its socket. An `x11` session has one from the start: whatever starts the
              session starts the X server first.
            '';
          };
        }
      );
      default = { };
      example = {
        dwm.type = "x11";
      };
      description = ''
        The graphical sessions installed, by name. A compositor's or window manager's module adds
        its own. Add an entry for a session of your own, and start it with
        {option}`providers.services.user.sessionCommand`.
      '';
    };

    enable = lib.mkOption {
      type = lib.types.bool;
      default = cfg.sessions != { };
      defaultText = lib.literalExpression "config.providers.graphical.sessions != { }";
      description = ''
        Whether users can have a graphical session. When off,
        {option}`providers.services.users.<name>.units.graphical` is left out.
      '';
    };
  };
}
