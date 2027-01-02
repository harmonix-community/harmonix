# `initctl`: one command to inspect and control units on any backend, including user trees
# (pkgs/harmonix/crates/ctl).
#
# Installed with hiPrio so it wins over backends' own `initctl`.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.providers.services;
  harmonixCtl = hlib.packages.harmonix.harmonix-ctl;
  sw = cfg.switch;

  # shutdown units have no process to control
  enabled = hlib.shutdown.bootSideOf cfg.units;
  unitsOf = u: u.units.login // u.units.graphical;
  userTrees = lib.filterAttrs (_: u: unitsOf u != { }) cfg.users;

  # A user's command from their implementation's `ctl` or `status`, or null. With one tree it is
  # that tree's; with two, `combine` makes one command of both.
  implField =
    user: field: combine:
    let
      f = (cfg.user.implementationOf user).${field} or null;
      trees = cfg.user.treesOf user;
    in
    if f == null then
      null
    else if lib.length trees == 1 then
      f (lib.head trees)
    else
      toString (hlib.shell.write "user-${field}-${user}" (combine f trees));

  # every tree's units
  statusOfAll = f: lib.concatMapStrings (tree: "${f tree}\n");

  # the tree that has the unit, or the first
  ctlOfOwner =
    f: trees:
    ''
      case "''${2:-}" in
    ''
    + lib.concatMapStrings (tree: ''
      ${
        lib.concatMapStringsSep " | " lib.escapeShellArg (lib.attrNames tree.units)
      }) exec ${f tree} "$@" ;;
    '') (lib.filter (tree: tree.units != { }) trees)
    + ''
      esac
      exec ${f (lib.head trees)} "$@"
    '';

  # the system tree needs the switch operations and a status command; user trees need ctl/status
  supported =
    sw.supported
    && cfg.ctl.status != null
    && lib.all (user: cfg.user.ctl user != null && cfg.user.status user != null) (
      lib.attrNames userTrees
    );

  # Which tree owns each unit name, known at build time. A name in two trees is reported as
  # ambiguous.
  index =
    map (n: {
      tree = "system";
      unit = n;
    }) (lib.attrNames enabled)
    ++ lib.concatLists (
      lib.mapAttrsToList (
        user: tree:
        map (n: {
          tree = user;
          unit = n;
        }) (lib.attrNames (unitsOf tree))
      ) userTrees
    );

  # The commands initctl runs, as filled in by the backend's options below.
  manifest = pkgs.writeText "initctl-manifest.json" (
    builtins.toJSON {
      shell = hlib.shell.sh;

      inherit index;

      system = {
        status = cfg.ctl.status;
        activate = toString sw.activate;
        deactivate = toString sw.deactivate;
      };

      users = lib.mapAttrs (user: _: {
        ctl = cfg.user.ctl user;
        status = cfg.user.status user;
      }) userTrees;

      shutdown = {
        reboot = config.providers.init.shutdownCommands.reboot or null;
        poweroff = config.providers.init.shutdownCommands.poweroff or null;
        halt = config.providers.init.shutdownCommands.halt or null;
      };
    }
  );

  # Binds the generic binary to this generation's manifest. A binary wrapper, not a shell
  # script.
  initctl = pkgs.runCommand "initctl" { nativeBuildInputs = [ pkgs.makeBinaryWrapper ]; } ''
    mkdir -p $out/bin
    makeWrapper ${lib.getExe harmonixCtl} $out/bin/initctl \
      --add-flags ${manifest}
  '';
in
{
  options.providers.services = {
    ctl.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      example = false;
      description = ''
        Whether to install `initctl` for inspecting and controlling units, where the
        implementation supports it.

        When off, each implementation's own tool is used instead.
      '';
    };

    ctl.status = lib.mkOption {
      type = with lib.types; nullOr str;
      default = null;
      internal = true;
      description = ''
        A command printing each system unit as `name<TAB>state`, one per line.

        The state must be one of `running`, `done` (a finished oneshot), `stopped` or
        `unknown`. Implementations map their own states onto these.

        Null if the implementation cannot report state; `initctl` is then not installed.
      '';
    };

    user.status = lib.mkOption {
      type = with lib.types; functionTo (nullOr str);
      readOnly = true;
      internal = true;
      default = user: implField user "status" statusOfAll;
      description = ''
        Given a user, a command printing that user's units in the format of
        {option}`providers.services.ctl.status`, or null. From the user's implementation.
      '';
    };

    user.ctl = lib.mkOption {
      type = with lib.types; functionTo (nullOr str);
      readOnly = true;
      internal = true;
      default = user: implField user "ctl" ctlOfOwner;
      description = ''
        Given a user, the command that controls that user's trees, or null. It takes a subcommand
        and a unit name, as `dinitctl` does. From the user's implementation.
      '';
    };
  };

  config = lib.mkIf cfg.ctl.enable {
    environment.systemPackages = lib.mkIf supported [ (lib.hiPrio initctl) ];

    warnings = lib.optional (cfg.backend != "none" && cfg.units != { } && !supported) ''
      the ${cfg.backend} services provider does not report unit state, so `initctl` is not
      installed - inspecting units needs that implementation's own tool.
    '';
  };
}
