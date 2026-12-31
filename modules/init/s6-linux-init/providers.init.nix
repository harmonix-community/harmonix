# A providers.init implementation backed by s6-linux-init. PID 1 is s6-svscan, and rc.init starts
# the service manager once it is up.
#
# It runs any service manager that offers providers.services.pid1.hosted. harmonix-rc is imported
# with it and is the default; the s6-rc backend defaults to this init.
{
  config,
  pkgs,
  lib,
  hlib,
  ...
}:
let
  cfg = config.init.s6-linux-init;
  rc = hlib.hosted;
  initLib = import ./tree.nix { inherit pkgs lib hlib; };

  skeleton = pkgs.runCommand "s6-linux-init-hosted-skeleton" { } ''
    mkdir -p $out

    # s6-linux-init runs this once s6-svscan is up, and waits for nothing
    cat > $out/rc.init <<'EOF'
    #!${pkgs.runtimeShell}
    exec ${cfg.rcInit}
    EOF

    # there are no runlevels
    printf '#!%s\n' ${pkgs.runtimeShell} > $out/runlevel

    # The maker's -1 puts this on the console as well as in the catch-all log.
    cat > $out/rc.shutdown <<'EOF'
    #!${pkgs.runtimeShell}
    ${cfg.rcShutdown}
    EOF

    printf '#!%s\n' ${pkgs.runtimeShell} > $out/rc.shutdown.final

    chmod +x $out/*
  '';

  tree = initLib.treeFor {
    inherit skeleton;
    # PID 1's PATH, which every service inherits: s6 only, for s6-svscan to exec s6-supervise
    path = [
      hlib.packages.s6.s6
    ];
  };
in
{
  options.providers.init.backend = lib.mkOption {
    type = lib.types.enum [ "s6-linux-init" ];
  };

  config = lib.mkMerge [
    (lib.mkIf (config.providers.init.backend == "s6-linux-init") {
      assertions = [ rc.assertion ];

      providers.init.exec = [ "${initLib.base}/bin/init" ];

      providers.services.initPaths =
        initLib.initPathsFor tree
        # s6-linux-init mounts none of these
        // hlib.backends.bareInitPaths;

      providers.init.shutdownCommands = initLib.shutdownCommands;
    })
  ];
}
