{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.dnsmasq;

  format = pkgs.formats.keyValue {
    listsAsDuplicateKeys = true;
    mkKeyValue =
      name: value: if value == true then name else lib.generators.mkKeyValueDefault { } "=" name value;
  };

  generate =
    name: value:
    format.generate name (
      lib.filterAttrs (_: v: v != [ ]) (
        lib.mapAttrs (_: v: lib.filter (item: item != false) (lib.toList v)) value
      )
    );

in
{
  imports = [ ./providers.services.nix ];

  options.services.dnsmasq = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [dnsmasq](${pkgs.dnsmasq.meta.homepage}) as a system service.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.dnsmasq;
      defaultText = lib.literalExpression "pkgs.dnsmasq";
      description = ''
        The package to use for `dnsmasq`.
      '';
    };

    inherit (hlib.options.accountOptions "dnsmasq" "dnsmasq") user group;

    settings = lib.mkOption {
      inherit (format) type;
      default = { };
      description = ''
        `dnsmasq` configuration. See [upstream documentation](${pkgs.dnsmasq.meta.homepage})
        for additional details.

        List values are written as repeated directives, boolean `true` values
        are written as bare directives and boolean `false` values are omitted.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    services.dnsmasq.settings.dhcp-leasefile = lib.mkDefault "/var/lib/dnsmasq/dnsmasq.leases";

    environment.systemPackages = [ cfg.package ];
    environment.etc."dnsmasq.conf".source = generate "dnsmasq.conf" cfg.settings;

    users = hlib.services.accountFor "dnsmasq" cfg {
      user = {
        isSystemUser = true;
      };
    };
  };
}
