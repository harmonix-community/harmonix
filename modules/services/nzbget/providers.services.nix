# services.nzbget as providers.services units
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.services.nzbget;

  logDir = "/var/log/nzbget";
  configFile = "${cfg.stateDir}/nzbget.conf";
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.nzbget =
      let
        configOpts = lib.concatLists (
          lib.mapAttrsToList (name: value: [
            "-o"
            "${name}=${toStr value}"
          ]) cfg.settings
        );
        toStr =
          v:
          if v == true then
            "yes"
          else if v == false then
            "no"
          else if lib.isInt v then
            toString v
          else
            v;

        script = hlib.shell.wrap "nzbget.sh" (
          [
            (lib.getExe cfg.package)
            "--configfile"
            "${configFile}"
          ]
          ++ configOpts
        );
      in
      {
        inherit (cfg) user group;

        description = "nzbget daemon";
        requires = [
          "tmpfiles-setup"
        ]
        ++ hlib.units.present [
          "syslogd"
          "nftables"
        ];

        # seeds the config file on first start
        type.service.command = hlib.shell.write "nzbget-server" ''
          if [ ! -f ${configFile} ]; then
            ${lib.getExe' pkgs.busybox "install"} -o ${cfg.user} -g ${cfg.group} -m 0700 ${cfg.package}/share/nzbget/nzbget.conf ${configFile}
          fi

          exec ${script} --server
        '';
      };

    providers.services.tmpfiles.rules = [
      {
        path = logDir;
        type.directory = {
          mode = "0750";
          inherit (cfg) user group;
        };
      }
    ]
    ++ lib.optional (cfg.stateDir == "/var/lib/nzbget") {
      path = cfg.stateDir;
      type.directory = {
        mode = "0750";
        inherit (cfg) user group;
      };
    };
  };
}
