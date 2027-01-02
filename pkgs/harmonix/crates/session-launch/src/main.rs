// Runs a login session: what a session command runs instead of its payload.
//
// No shell runs, so configuration values cannot execute anything; see `expand`. The
// configuration is a directory of files written by modules/providers/services/users.nix.
//
// In order:
//
//   1. set the user's session variables, so the payload passes them on
//   2. start the session bus, unless there is one, before the payload registers on it
//   3. start the supervisor of the user's login tree, whose units need no display
//   4. start the payload: a compositor, a shell, whatever the session is
//   5. run `--session-env` until it succeeds, which is readiness, and export what it prints
//      (e.g. the wayland socket)
//   6. if the session has a display, start the supervisor of the user's graphical tree, which
//      inherits all of that and passes it to its units
//   7. wait for the payload, then stop the graphical tree, the login tree, and the bus, then
//      kill what is left in the session's cgroup

use std::collections::BTreeMap;
use std::env;
use std::ffi::OsString;
use std::fs;
use std::io::{self, BufRead, BufReader, PipeWriter, Write};
use std::os::unix::process::ExitStatusExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitStatus, Stdio};
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::Mutex;
use std::thread::sleep;
use std::time::Duration;

/// the generated configuration. A fixed path, as `sessionLauncher` is used with no arguments.
const CONFIG_DIR: &str = "/etc/harmonix/session-launch";

const POLL: Duration = Duration::from_millis(100);

/// how long the payload may take to become ready before a warning. The wait itself is
/// unbounded; it ends when the payload exits.
const READY_REPORT_AFTER: u32 = 300;

/// how long a supervisor has to stop before SIGKILL
const STOP_GRACE: u32 = 50;

/// how long teardown waits for the logger to drain; a payload's last lines say why it died
const DRAIN_GRACE: u32 = 10;

/// the writing end of the pipe to the `--log` logger, if any. `warn` writes here too.
static LOG: Mutex<Option<PipeWriter>> = Mutex::new(None);

/// the session's cgroup, cleared when it ends; see `session_cgroup`
static SESSION: Mutex<Option<PathBuf>> = Mutex::new(None);

/// the last of SIGHUP, SIGINT and SIGTERM this process received and has not yet passed on
static PENDING: AtomicI32 = AtomicI32::new(0);

// the same numbers on Linux and FreeBSD
const SIGHUP: i32 = 1;
const SIGINT: i32 = 2;
const SIGTERM: i32 = 15;

extern "C" {
    // libc's, which std links already
    fn signal(signum: i32, handler: extern "C" fn(i32)) -> usize;
}

extern "C" fn on_signal(signum: i32) {
    PENDING.store(signum, Ordering::SeqCst);
}

/// Catch what ends a session from outside: a hangup, ^C, or the display manager's TERM. Left
/// alone, they would end this process and leave the user's tree running.
fn catch_signals() {
    for signum in [SIGHUP, SIGINT, SIGTERM] {
        // SAFETY: the handler only stores to an atomic
        unsafe {
            signal(signum, on_signal);
        }
    }
}

fn warn(args: std::fmt::Arguments) {
    let line = format!("session-launch: {args}\n");

    if let Ok(log) = LOG.lock() {
        if let Some(mut writer) = log.as_ref() {
            let _ = writer.write_all(line.as_bytes());
            return;
        }
    }

    let _ = io::stderr().write_all(line.as_bytes());
}

macro_rules! warn {
    ($($arg:tt)*) => { warn(format_args!($($arg)*)) };
}

/// what the system knows about one of a user's trees.
struct TreeConfig {
    /// the argv that supervises the tree's units, run as the user in the session
    supervisor: Vec<String>,
    /// the signal that asks the supervisor to stop (`supervisor.stopSignal`)
    stop_signal: String,
    /// what stops it, if not a signal; see `supervisor.stop`
    stop: Option<Vec<String>>,
}

impl TreeConfig {
    /// None for a tree that is not declared
    fn load(dir: &Path) -> Option<TreeConfig> {
        Some(TreeConfig {
            supervisor: read_argv(&dir.join("supervisor"))?,
            stop_signal: read_field(&dir.join("stop-signal")).unwrap_or_else(|| "TERM".into()),
            stop: read_argv(&dir.join("stop")),
        })
    }
}

/// what the system knows about one user.
struct UserConfig {
    /// units that need no display
    login: Option<TreeConfig>,
    /// units that need one; None when the user has none
    graphical: Option<TreeConfig>,
    /// the user's logger argv (`users.<name>.log.command`), `%n` not yet substituted
    log: Option<Vec<String>>,
    /// the user's session environment, set before the payload, in a stable order
    variables: BTreeMap<String, String>,
}

struct Config {
    /// `kill`, by store path: std can only send SIGKILL
    kill: PathBuf,
    /// the session bus daemon argv, or None without dbus. From the configuration, not PATH.
    bus: Option<Vec<String>>,
    users: BTreeMap<String, UserConfig>,
    /// top-level cgroups that hold units, not sessions; see `session_cgroup`
    unit_groups: Vec<String>,
}

/// A file's contents without the trailing newline, or None if missing (distinct from empty).
fn read_field(path: &Path) -> Option<String> {
    let text = fs::read_to_string(path).ok()?;
    Some(text.trim_end_matches('\n').to_string())
}

/// An argv, one argument per line, so nothing needs quoting. Arguments cannot contain newlines.
fn read_argv(path: &Path) -> Option<Vec<String>> {
    let text = read_field(path)?;
    let argv: Vec<String> = text.lines().map(str::to_string).collect();
    if argv.is_empty() {
        None
    } else {
        Some(argv)
    }
}

impl Config {
    fn load(dir: &Path) -> io::Result<Config> {
        let kill = PathBuf::from(
            read_field(&dir.join("kill"))
                .unwrap_or_else(|| "/run/current-system/sw/bin/kill".into()),
        );

        let mut users = BTreeMap::new();
        let users_dir = dir.join("users");
        if users_dir.is_dir() {
            for entry in fs::read_dir(&users_dir)? {
                let entry = entry?;
                let name = entry.file_name().to_string_lossy().into_owned();
                let path = entry.path();

                let mut variables = BTreeMap::new();
                if let Some(text) = read_field(&path.join("variables")) {
                    for line in text.lines() {
                        // NAME=VALUE, split on the first `=` only: a value may contain them.
                        if let Some((name, value)) = line.split_once('=') {
                            variables.insert(name.to_string(), value.to_string());
                        }
                    }
                }

                users.insert(
                    name,
                    UserConfig {
                        login: TreeConfig::load(&path.join("login")),
                        graphical: TreeConfig::load(&path.join("graphical")),
                        log: read_argv(&path.join("log")),
                        variables,
                    },
                );
            }
        }

        Ok(Config {
            kill,
            bus: read_argv(&dir.join("bus")),
            users,
            unit_groups: read_field(&dir.join("unit-groups"))
                .map(|text| text.lines().map(String::from).collect())
                .unwrap_or_default(),
        })
    }
}

struct Args {
    user: String,
    /// an executable, run with no arguments (no shell)
    session_env: Option<PathBuf>,
    /// the name the user's logger gets as `%n`, or None to leave output where it was
    log: Option<String>,
    payload: Vec<OsString>,
}

/// The user this process runs as, by name: the default for `--user`. From the real uid and
/// /etc/passwd, not `$USER`, which may be stale under `setpriv --reuid`.
fn current_user() -> Option<String> {
    let status = fs::read_to_string("/proc/self/status").ok()?;
    let uid = status
        .lines()
        .find_map(|line| line.strip_prefix("Uid:"))?
        .split_whitespace()
        .next()?
        .to_string();

    fs::read_to_string("/etc/passwd")
        .ok()?
        .lines()
        .find_map(|line| {
            let mut fields = line.split(':');
            let name = fields.next()?;
            (fields.nth(1)? == uid).then(|| name.to_string())
        })
}

fn usage(message: &str) -> ! {
    warn!("{message}");
    std::process::exit(2);
}

fn parse_args() -> Args {
    let mut user = None;
    let mut session_env = None;
    let mut log = None;
    let mut payload = Vec::new();

    let mut args = env::args_os().skip(1);
    while let Some(arg) = args.next() {
        match arg.to_string_lossy().as_ref() {
            "--user" => {
                user = Some(match args.next() {
                    Some(v) => v.to_string_lossy().into_owned(),
                    None => usage("--user needs a value"),
                })
            }
            "--session-env" => {
                session_env = Some(match args.next() {
                    Some(v) => PathBuf::from(v),
                    None => usage("--session-env needs a value"),
                })
            }
            "--log" => {
                log = Some(match args.next() {
                    Some(v) => v.to_string_lossy().into_owned(),
                    None => usage("--log needs a name"),
                })
            }
            "--" => {
                payload.extend(args);
                break;
            }
            other => usage(&format!("unrecognised argument {other}")),
        }
    }

    let Some(user) = user.or_else(current_user) else {
        usage("--user was not given, and the current uid has no entry in /etc/passwd")
    };
    if payload.is_empty() {
        usage("nothing to run");
    }

    Args {
        user,
        session_env,
        log,
        payload,
    }
}

/// Substitute variable references in a session variable's value.
///
/// Recognises `$NAME`, `${NAME}`, `${NAME:+text}` and `${NAME:-text}`, as in a shell. Anything
/// else is literal, so `$(cmd)` is text. Unset is empty. Variables are set in order, so a
/// reference sees earlier ones.
///
/// Needed for `SSH_AUTH_SOCK=$XDG_RUNTIME_DIR/ssh-agent` and environment.d(5)'s
/// `${XDG_CONFIG_DIRS:+:$XDG_CONFIG_DIRS}`.
fn expand(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = String::with_capacity(input.len());
    let mut i = 0;

    while i < bytes.len() {
        if bytes[i] != b'$' {
            // not a reference. Byte indexing is safe: the matched bytes are ASCII.
            let start = i;
            while i < bytes.len() && bytes[i] != b'$' {
                i += 1;
            }
            out.push_str(&input[start..i]);
            continue;
        }

        // `${...}`
        if let Some(b'{') = bytes.get(i + 1) {
            if let Some(end) = input[i + 2..].find('}') {
                let body = &input[i + 2..i + 2 + end];
                i = i + 3 + end;

                let (name, alternate) = match body.find(":+") {
                    Some(at) => (&body[..at], Some((true, &body[at + 2..]))),
                    None => match body.find(":-") {
                        Some(at) => (&body[..at], Some((false, &body[at + 2..]))),
                        None => (body, None),
                    },
                };

                if !is_name(name) {
                    // not a reference after all, so it is the text it looks like
                    out.push_str("${");
                    out.push_str(body);
                    out.push('}');
                    continue;
                }

                let value = env::var(name).unwrap_or_default();
                match alternate {
                    Some((when_set, text)) => {
                        if when_set == !value.is_empty() {
                            out.push_str(&expand(text));
                        }
                    }
                    None => out.push_str(&value),
                }
                continue;
            }

            // an unclosed `${`, which is text
            out.push('$');
            i += 1;
            continue;
        }

        // `$NAME`
        let start = i + 1;
        let mut end = start;
        while end < bytes.len() && is_name_byte(bytes[end], end == start) {
            end += 1;
        }

        if end == start {
            // a bare `$`: literal, which is what makes `$(hostname)` text rather than a command
            out.push('$');
            i += 1;
            continue;
        }

        out.push_str(&env::var(&input[start..end]).unwrap_or_default());
        i = end;
    }

    out
}

fn is_name_byte(b: u8, first: bool) -> bool {
    b == b'_' || b.is_ascii_alphabetic() || (!first && b.is_ascii_digit())
}

fn is_name(name: &str) -> bool {
    !name.is_empty()
        && name
            .bytes()
            .enumerate()
            .all(|(i, b)| is_name_byte(b, i == 0))
}

/// A command from an argv. No shell, so a redirection or pipe is a literal argument.
fn command(argv: &[String]) -> Command {
    let mut c = Command::new(&argv[0]);
    c.args(&argv[1..]);
    c
}

/// the status a process exited with, as a shell would report it: a signal becomes 128 + n.
fn status_code(status: ExitStatus) -> i32 {
    status
        .code()
        .unwrap_or_else(|| 128 + status.signal().unwrap_or(0))
}

/// Run `--session-env` until it succeeds, exporting what it printed.
///
/// Err with the payload's status if the payload exits first.
fn await_session(
    config: &Config,
    probe: &Path,
    payload: &mut Child,
    payload_argv0: &str,
) -> Result<(), i32> {
    let mut asked = None;
    let mut waited = 0u32;

    loop {
        let output = Command::new(probe).stderr(Stdio::null()).output();

        if let Ok(output) = output {
            if output.status.success() {
                // one NAME=VALUE per line
                for line in String::from_utf8_lossy(&output.stdout).lines() {
                    if let Some((name, value)) = line.split_once('=') {
                        env::set_var(name, value);
                    }
                }
                return Ok(());
            }
        }

        if let Ok(Some(status)) = payload.try_wait() {
            warn!("{payload_argv0} exited before the session was ready");
            return Err(status_code(status));
        }

        forward_signals(config, payload, &mut asked);
        sleep(POLL);
        waited += 1;

        if waited == READY_REPORT_AFTER {
            warn!("still waiting for the session after 30s");
        }
    }
}

/// Pass a caught signal on to the payload, so the session ends the usual way: the payload
/// exits, then the tree and the bus stop. A payload still running a grace period later is
/// killed. `asked`: polls since the first signal was passed on.
fn forward_signals(config: &Config, payload: &mut Child, asked: &mut Option<u32>) {
    let signum = PENDING.swap(0, Ordering::SeqCst);
    if signum != 0 {
        let _ = Command::new(&config.kill)
            .arg(format!("-{signum}"))
            .arg(payload.id().to_string())
            .status();
        asked.get_or_insert(0);
    }

    if let Some(waited) = asked {
        *waited += 1;
        if *waited == STOP_GRACE {
            warn!("the session did not end on its signal; killing it");
            let _ = payload.kill();
        }
    }
}

/// One of the user's trees, while the session runs.
struct Tree<'a> {
    config: &'a TreeConfig,
    /// what it is called in warnings
    name: String,
    supervisor: Child,
    /// the supervisor has exited, and that has been reported
    gone: bool,
}

/// Start a tree's supervisor, which inherits this process's environment as it is now.
fn start_tree<'a>(config: Option<&'a TreeConfig>, scope: &str, user: &str) -> Option<Tree<'a>> {
    let config = config?;
    let name = format!("{scope} supervisor for {user}");
    let (out, err) = output();
    match command(&config.supervisor).stdout(out).stderr(err).spawn() {
        Ok(supervisor) => Some(Tree {
            config,
            name,
            supervisor,
            gone: false,
        }),
        Err(error) => {
            warn!("could not start the {name}: {error}");
            None
        }
    }
}

/// Whether the session has a display for graphical units. An empty variable is an unset one.
fn has_display() -> bool {
    ["WAYLAND_DISPLAY", "DISPLAY"]
        .iter()
        .any(|name| env::var_os(name).is_some_and(|value| !value.is_empty()))
}

/// Wait for the payload, polling so a failed supervisor is reported when it fails. The session
/// continues without that tree.
fn await_payload(config: &Config, payload: &mut Child, trees: &mut [Tree]) -> i32 {
    let mut asked = None;

    loop {
        if let Ok(Some(status)) = payload.try_wait() {
            return status_code(status);
        }

        for tree in trees.iter_mut().filter(|tree| !tree.gone) {
            if let Ok(Some(status)) = tree.supervisor.try_wait() {
                tree.gone = true;
                let code = status_code(status);
                if code != 0 {
                    warn!("the {} exited {code}", tree.name);
                }
            }
        }

        forward_signals(config, payload, &mut asked);
        sleep(POLL);
    }
}

/// Wait for a child asked to stop, killing it after the grace period.
fn reap_within_grace(child: &mut Child, what: &str) {
    let mut waited = 0u32;
    while waited < STOP_GRACE {
        if let Ok(Some(_)) = child.try_wait() {
            return;
        }
        sleep(POLL);
        waited += 1;
    }

    warn!("{what} did not stop; killing it");
    let _ = child.kill();
    let _ = child.wait();
}

/// stop the supervisor, by whichever means the implementation named, and make sure it is gone.
fn stop_tree(config: &Config, tree: &mut Tree) {
    if let Ok(Some(_)) = tree.supervisor.try_wait() {
        // already gone, and already reported by `await_payload` if it mattered
        return;
    }

    match &tree.config.stop {
        Some(argv) => {
            let _ = command(argv).status();
        }
        None => {
            let _ = Command::new(&config.kill)
                .arg(format!("-{}", tree.config.stop_signal))
                .arg(tree.supervisor.id().to_string())
                .status();
        }
    }

    reap_within_grace(&mut tree.supervisor, &format!("the {}", tree.name));
}

/// This session's cgroup: whichever the login put it in, from elogind, sessiond or harmonix's
/// PAM step. Laid out, the login is in `<session>/session` and the user's units in
/// `<session>/delegated`. None when it is the root or a unit's cgroup (a login nothing placed,
/// still in its display manager's), which must not be swept.
fn session_cgroup(config: &Config) -> Option<PathBuf> {
    let own = fs::read_to_string("/proc/self/cgroup").ok()?;
    let own = own.lines().find_map(|line| line.strip_prefix("0::"))?;
    let path = own.strip_suffix("/session").unwrap_or(own);
    let top = path.trim_start_matches('/').split('/').next().unwrap_or("");
    let unit = config
        .unit_groups
        .iter()
        .any(|group| top == group || top.strip_suffix(".slice") == Some(group.as_str()));
    if top.is_empty() || unit {
        warn!("the session has no cgroup of its own ({own}); what it leaves behind stays");
        return None;
    }
    Some(PathBuf::from(format!("/sys/fs/cgroup{path}")))
}

/// Every pid in the cgroup at `dir` and below it.
fn pids_below(dir: &Path, pids: &mut Vec<String>) {
    if let Ok(procs) = fs::read_to_string(dir.join("cgroup.procs")) {
        pids.extend(procs.lines().map(String::from));
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        if entry.file_type().is_ok_and(|kind| kind.is_dir()) {
            pids_below(&entry.path(), pids);
        }
    }
}

/// Kill everything left in the session's cgroup but this process: what the payload, the bus or
/// the user's units started and left running. By pid: the user may not own `cgroup.kill`.
fn clear_session(config: &Config, session: &Path) {
    let me = std::process::id().to_string();
    let mut pids = Vec::new();
    pids_below(session, &mut pids);
    pids.retain(|pid| *pid != me);
    if !pids.is_empty() {
        let _ = Command::new(&config.kill).arg("-KILL").args(&pids).status();
    }
}

/// stdout and stderr for a child: the logger's pipe with `--log`, otherwise inherited.
fn output() -> (Stdio, Stdio) {
    let clone = || {
        LOG.lock()
            .ok()?
            .as_ref()
            .and_then(|writer| writer.try_clone().ok())
            .map(Stdio::from)
    };

    match (clone(), clone()) {
        (Some(out), Some(err)) => (out, err),
        _ => (Stdio::inherit(), Stdio::inherit()),
    }
}

/// Start the user's logger, `%n` replaced with `name`, reading a pipe. Returns the pipe's
/// writing end and the logger. It runs as this process does: as the user.
fn start_logger(argv: &[String], name: &str) -> io::Result<(PipeWriter, Child)> {
    let argv: Vec<String> = argv.iter().map(|arg| arg.replace("%n", name)).collect();
    let (reader, writer) = io::pipe()?;
    let child = command(&argv).stdin(Stdio::from(reader)).spawn()?;
    Ok((writer, child))
}

/// Start the session bus, unless the session already has one.
///
/// The socket is `unix:dir=` in the runtime directory, so two sessions of one user do not
/// collide. Children learn the address by inheritance.
fn start_bus(argv: &[String]) -> Option<Child> {
    if env::var_os("DBUS_SESSION_BUS_ADDRESS").is_some() {
        return None;
    }

    let mut daemon = command(argv);
    daemon.arg("--nofork").arg("--print-address");
    if let Some(dir) = env::var_os("XDG_RUNTIME_DIR") {
        let mut address = OsString::from("--address=unix:dir=");
        address.push(dir);
        daemon.arg(address);
    }

    let (_, err) = output();
    let mut child = match daemon.stdout(Stdio::piped()).stderr(err).spawn() {
        Ok(child) => child,
        Err(error) => {
            warn!("could not start the session bus: {error}");
            return None;
        }
    };

    // the daemon prints its address once listening, which is the readiness check
    let mut address = String::new();
    let read = child
        .stdout
        .take()
        .map(|stdout| BufReader::new(stdout).read_line(&mut address));

    let address = address.trim_end();
    if !matches!(read, Some(Ok(n)) if n > 0) || address.is_empty() {
        warn!("the session bus exited without an address; the session has no bus");
        let _ = child.kill();
        let _ = child.wait();
        return None;
    }

    env::set_var("DBUS_SESSION_BUS_ADDRESS", address);
    Some(child)
}

/// stop the bus, after the tree, and wait for it.
fn stop_bus(config: &Config, child: &mut Child) {
    if let Ok(Some(_)) = child.try_wait() {
        return;
    }

    let _ = Command::new(&config.kill)
        .arg("-TERM")
        .arg(child.id().to_string())
        .status();

    reap_within_grace(child, "the session bus");
}

/// The end of every session: stop the trees, last started first, then the bus, let the logger drain, exit with the payload's status.
fn finish(
    config: &Config,
    trees: &mut [Tree],
    bus: Option<&mut Child>,
    logger: Option<&mut Child>,
    status: i32,
) -> ! {
    for tree in trees.iter_mut().rev() {
        stop_tree(config, tree);
    }

    if let Some(child) = bus {
        stop_bus(config, child);
    }

    if let Some(child) = logger {
        // the logger ends when the last writer closes. Bounded: a bus-activated process may
        // still hold the pipe. Not killed after: it finishes on its own once that process ends.
        if let Ok(mut log) = LOG.lock() {
            log.take();
        }

        let mut waited = 0u32;
        while !matches!(child.try_wait(), Ok(Some(_))) && waited < DRAIN_GRACE {
            sleep(POLL);
            waited += 1;
        }
    }

    // nothing of the session outlives it, the logger included once it has had its time
    if let Some(session) = SESSION.lock().ok().and_then(|s| s.clone()) {
        clear_session(config, &session);
    }

    std::process::exit(status);
}

fn main() {
    catch_signals();
    let args = parse_args();

    let config = match Config::load(Path::new(CONFIG_DIR)) {
        Ok(config) => config,
        Err(error) => {
            warn!("could not read {CONFIG_DIR}: {error}");
            std::process::exit(1);
        }
    };

    let user = config.users.get(&args.user);

    if let Ok(mut session) = SESSION.lock() {
        *session = session_cgroup(&config);
    }

    // before anything else starts, so this program's own warnings go to the log too
    let mut logger = match (&args.log, user.and_then(|user| user.log.as_deref())) {
        (Some(name), Some(argv)) => match start_logger(argv, name) {
            Ok((writer, child)) => {
                if let Ok(mut log) = LOG.lock() {
                    *log = Some(writer);
                }
                Some(child)
            }
            Err(error) => {
                warn!("could not start the logger for {}: {error}", args.user);
                None
            }
        },
        _ => None,
    };

    if user.is_none() {
        // not fatal: the session still starts
        warn!("no service tree is declared for {}", args.user);
    }

    // before the payload, so everything it spawns inherits them
    if let Some(user) = user {
        for (name, value) in &user.variables {
            env::set_var(name, expand(value));
        }
    }

    let mut bus = config.bus.as_deref().and_then(start_bus);

    // before the payload: nothing in it needs the display, and the payload may use its units
    let mut trees: Vec<Tree> = user
        .and_then(|user| start_tree(user.login.as_ref(), "login", &args.user))
        .into_iter()
        .collect();

    let payload_argv0 = args.payload[0].to_string_lossy().into_owned();
    let (out, err) = output();
    let mut payload = match Command::new(&args.payload[0])
        .args(&args.payload[1..])
        .stdout(out)
        .stderr(err)
        .spawn()
    {
        Ok(child) => child,
        Err(error) => {
            warn!("could not run {payload_argv0}: {error}");
            finish(&config, &mut trees, bus.as_mut(), logger.as_mut(), 1);
        }
    };

    if let Some(probe) = &args.session_env {
        if let Err(status) = await_session(&config, probe, &mut payload, &payload_argv0) {
            finish(&config, &mut trees, bus.as_mut(), logger.as_mut(), status);
        }
    }

    // after readiness, so the supervisor passes on what `--session-env` printed
    if has_display() {
        trees.extend(
            user.and_then(|user| start_tree(user.graphical.as_ref(), "graphical", &args.user)),
        );
    }

    let status = await_payload(&config, &mut payload, &mut trees);

    finish(&config, &mut trees, bus.as_mut(), logger.as_mut(), status);
}
