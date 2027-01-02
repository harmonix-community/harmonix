{
  modules,
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.sessiond;

  format = pkgs.formats.toml { };
  configFile = format.generate "sessiond.toml" cfg.settings;

  # what the cgroup assertion pins
  srcHash = cfg.package.src.outputHash or "unknown";
  patches = cfg.package.patches or [ ];
in
{
  imports = [
    ./providers.services.nix
    modules.polkit
  ];

  options.providers.session.backend = lib.mkOption {
    type = lib.types.enum [ "sessiond" ];
  };

  options.services.sessiond = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [sessiond](${pkgs.sessiond.meta.homepage}) as a system service.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.sessiond;
      defaultText = lib.literalExpression "pkgs.sessiond";
      description = ''
        The package to use for `sessiond`.
      '';
    };

    debug = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable debug logging.
      '';
    };

    settings = lib.mkOption {
      inherit (format) type;
      default = { };
      description = ''
        `sessiond` configuration. See [upstream documentation](https://r0chd.tngl.io/sessiond/configuration.html)
        for additional details.
      '';
    };

    configFile = hlib.options.configFileOption configFile;
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      providers.session.backend = lib.mkDefault "sessiond";

      environment.systemPackages = [ cfg.package ];

      services.dbus.enable = true;
      services.dbus.packages = [ cfg.package ];

      services.polkit.enable = true;

      # A device's seat from its parent, as elogind's 73-seat-late.rules does. Rules that assign a
      # seat often match the parent (an input device's `name` is on inputN, not its event node),
      # and libinput reads the seat from the node it opens; without this, such a device stays on
      # seat0 and the compositor takes it (the Touch Bar on Apple Silicon, for one).
      providers.devices.rules.packages = [
        (pkgs.writeTextDir "lib/udev/rules.d/73-sessiond-seat-late.rules" ''
          ACTION=="remove", GOTO="sessiond_seat_late_end"
          ENV{ID_SEAT}=="", IMPORT{parent}="ID_SEAT"
          LABEL="sessiond_seat_late_end"
        '')
      ];

      assertions = [
        {
          # The cgroup wrapper in providers.services.nix is for this source only.
          assertion = srcHash == "sha256-X2ePs10hjZNOcHAJuN4J5KeBQaW24E2jMRq0biNdY3E=" && patches == [ ];
          message = ''
            services.sessiond: the package source is now ${srcHash} with ${toString (lib.length patches)}
            patches, but the cgroup workaround in modules/services/sessiond/providers.services.nix
            is for sessiond 0.3.0 only. Check that this source makes users' cgroups correctly when
            started in the root cgroup, then remove the wrapper and this assertion.
          '';
        }
      ];
    })

    (lib.mkIf (config.providers.session.backend == "sessiond") {
      providers.session.pamModule = "${cfg.package}/lib/security/pam_sessiond.so";
      providers.session.cgroup = "made";

      assertions = [
        {
          assertion = cfg.enable;
          message = ''
            providers.session.backend is "sessiond", which needs services.sessiond.enable.
          '';
        }
      ];
    })
  ];
}
