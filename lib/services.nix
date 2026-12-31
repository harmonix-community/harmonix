# Configuration services share.
{
  lib,
  pkgs,
  config,
  hlib,
  ...
}:
{
  # `users` entries for a service's account: its user and group, each only if `cfg` leaves it
  # at `account`. `user` and `group` add attributes to them.
  accountFor =
    account: cfg:
    {
      user ? { },
      group ? { },
    }:
    {
      users = lib.mkIf (cfg.user == account) {
        ${account} = {
          inherit (cfg) group;
        }
        // user;
      };
      groups = lib.mkIf (cfg.group == account) { ${account} = group; };
    };

  # The polkit rule granting `groups` every action whose id starts with `prefix`; "" for no
  # groups. Pairs with polkitGroupsOption.
  polkitGroupsRule =
    prefix: groups:
    lib.optionalString (groups != [ ]) ''
      polkit.addRule(function(action, subject) {
        if (action.id.startsWith("${prefix}")) {
          var groups = ${builtins.toJSON groups};

          if (groups.some(function(group) {
            return subject.isInGroup(group);
          })) {
            return polkit.Result.YES;
          }
        }

        return polkit.Result.NOT_HANDLED;
      });
    '';

  # The PAM session line that gives a login its runtime directory, from whichever of sessiond,
  # elogind or seatd is on; "" for none.
  pamRundirSession =

    if config.services.sessiond.enable or false then
      "session optional ${config.services.sessiond.package}/lib/security/pam_sessiond.so"
    else if config.services.elogind.enable or false then
      "session optional ${pkgs.elogind}/lib/security/pam_elogind.so"
    else if config.services.seatd.enable or false then
      "session optional ${pkgs.pam_rundir}/lib/security/pam_rundir.so"
    else
      "";

  # The PAM session line that puts a login in user/<name>/session-<pid>, where harmonix makes
  # cgroups itself (providers.services.features.emulated.cgroups); "" otherwise.
  pamCgroupSession =
    let
      cfg = config.providers.services;
    in
    lib.optionalString (
      cfg.supportedFeatures.cgroups && !cfg.features.native.cgroups
    ) "session optional pam_exec.so quiet ${hlib.emulation.sessionCgroup}";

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
}
