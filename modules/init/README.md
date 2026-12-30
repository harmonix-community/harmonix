# init

Each directory is one init or service manager, imported on its own, e.g. `imports = [ modules.dinit ];`.

Service managers implement `providers.services`: they run the units. PID 1 inits implement `providers.init`:
they boot the machine and start a service manager. Some service managers can be PID 1 themselves, through
`providers.services.pid1.exec`. Those that offer `providers.services.pid1.hosted` can run under a PID 1 init.

| | implements | PID 1 |
|---|---|---|
| finit, systemd | `providers.services` | itself |
| dinit, openrc | `providers.services` | itself, or a PID 1 init |
| perp, harmonix-rc | `providers.services` | a PID 1 init |
| runit, s6-rc | `providers.services` | a PID 1 init: runit-init and s6-linux-init by default |
| nxinit, sinit, runit-init, s6-linux-init | `providers.init` | itself, running harmonix-rc by default |

## Files

Every directory has the same layout. A file is there only if the init needs it.

- `default.nix`: the `init.<name>.*` options, and what they set: `enable` picks the backend,
  `userSupervisor` the users' backend. It imports the rest.
- `providers.services.nix`: the `providers.services` backend. It turns units into this manager's
  configuration, and provides boot, switch, status and per-user supervisors.
- `providers.init.nix`: the `providers.init` backend. It sets what PID 1 execs, the paths it mounts,
  and its shutdown commands.
- `initrd.nix`: the backend for the initrd's units, `providers.services.initrd`.
- `tree.nix`: a plain function, not a module, from a set of units to this manager's files: the system,
  each user's tree and the initrd all build theirs with it. For s6-linux-init, the init directory.
- `format.nix`: the syntax of the manager's configuration files, for dinit and finit.
- `package.nix`: finit only. finit built with the options the backend relies on.
