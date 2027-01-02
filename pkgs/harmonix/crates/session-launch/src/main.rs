// Runs a login session: what a session command runs instead of its payload.
//
// No shell runs, so configuration values cannot execute anything; see `expand`. The
// configuration is a directory of files written by modules/providers/services/users.nix.
//
// In order:
//
//   1. set the user's session variables, so the payload passes them on
//   2. start the session bus, unless there is one, before the payload registers on it
//   3. start the supervisor, which passes all of that on to the user's login units
//   4. start the payload: a compositor, a shell, whatever the session is
//   5. run `--session-env` until it succeeds, which is readiness, and export what it prints
//      (e.g. the wayland socket)
//   6. if the session has a display, open the lock on the user's graphical units, which their
//      supervisor has left down; see `Lock`
//   7. wait for the payload, then close the lock, stop the tree, then the bus, then kill what is
//      left in the session's cgroup

use std::collections::BTreeMap;
use std::env;
use std::ffi::OsString;
use std::fs::{self, File};
use std::io::{self, BufRead, BufReader, PipeWriter, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::OpenOptionsExt;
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

/// What graphical units are told of the session, besides the user's session variables and what
/// `--session-env` printed. Their supervisor may have been running before any of it was known.
const DISPLAY_VARIABLES: [&str; 8] = [
    "WAYLAND_DISPLAY",
    "DISPLAY",
    "XAUTHORITY",
    "DBUS_SESSION_BUS_ADDRESS",
    "XDG_CURRENT_DESKTOP",
    "XDG_SESSION_DESKTOP",
    "XDG_SESSION_TYPE",
    "XDG_SESSION_ID",
];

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

/// what the system knows about one user's tree.
struct UserConfig {
    /// the argv that supervises the user's units, run as the user in the session
    supervisor: Vec<String>,
    /// the user's directory, for the locks and the display's variables
    root: PathBuf,
    /// the signal that asks the supervisor to stop (`supervisor.stopSignal`)
    stop_signal: String,
    /// what stops it, if not a signal; see `supervisor.stop`
    stop: Option<Vec<String>>,
    /// the user's logger argv (`users.<name>.log.command`), `%n` not yet substituted
    log: Option<Vec<String>>,
    /// the user's session environment, set before the payload, in a stable order
    variables: BTreeMap<String, String>,
    /// the lock on the user's graphical units, or None when they have none
    graphical: Option<GraphicalConfig>,
}

/// how to start and stop a user's graphical units
struct GraphicalConfig {
    /// the argv that starts them, once the supervisor is up
    open: Vec<String>,
    /// the argv that stops them
    close: Vec<String>,
}

impl GraphicalConfig {
    fn load(dir: &Path) -> Option<GraphicalConfig> {
        Some(GraphicalConfig {
            open: read_argv(&dir.join("open"))?,
            close: read_argv(&dir.join("close"))?,
        })
    }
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

                // not an error here; the contract refuses that at evaluation
                let Some(supervisor) = read_argv(&path.join("supervisor")) else {
                    continue;
                };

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
                        supervisor,
                        root: PathBuf::from(read_field(&path.join("root")).unwrap_or_default()),
                        stop_signal: read_field(&path.join("stop-signal"))
                            .unwrap_or_else(|| "TERM".into()),
                        stop: read_argv(&path.join("stop")),
                        log: read_argv(&path.join("log")),
                        variables,
                        graphical: GraphicalConfig::load(&path.join("graphical")),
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
/// Returns the names it exported, or Err with the payload's status if the payload exits first.
fn await_session(
    config: &Config,
    probe: &Path,
    payload: &mut Child,
    payload_argv0: &str,
) -> Result<Vec<String>, i32> {
    let mut asked = None;
    let mut waited = 0u32;

    loop {
        let output = Command::new(probe).stderr(Stdio::null()).output();

        if let Ok(output) = output {
            if output.status.success() {
                let mut names = Vec::new();
                // one NAME=VALUE per line
                for line in String::from_utf8_lossy(&output.stdout).lines() {
                    if let Some((name, value)) = line.split_once('=') {
                        env::set_var(name, value);
                        names.push(name.to_string());
                    }
                }
                return Ok(names);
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

/// Whether the session has a display. An empty variable is an unset one.
fn has_display() -> bool {
    ["WAYLAND_DISPLAY", "DISPLAY"]
        .iter()
        .any(|name| env::var_os(name).is_some_and(|value| !value.is_empty()))
}

/// Whether the user's supervisor is another session's: a user has one, which the session that
/// started it also stops. Otherwise it is this session's for as long as the file is open.
fn supervise(root: &Path) -> (Option<File>, bool) {
    // without the directory there is nowhere to ask, and the supervisor is this session's
    match File::create(root.join("supervisor.lock")) {
        Ok(file) => match file.try_lock() {
            Ok(()) => (Some(file), false),
            Err(_) => (None, true),
        },
        Err(_) => (None, false),
    }
}

/// The lock on a user's graphical units, held by the session they belong to. A user has one
/// supervisor, so only one of their sessions can have them, and only that one may stop them.
struct Lock<'a> {
    config: &'a GraphicalConfig,
    root: &'a Path,
    user: &'a str,
    /// locked while this is open, and so released if this process dies
    _file: File,
    /// the command starting the units, until it is done
    opening: Option<Child>,
}

impl<'a> Lock<'a> {
    /// Write the display's variables where the units read them, and start the units. Does not
    /// wait for them: the supervisor may still be coming up.
    fn open(
        config: &'a GraphicalConfig,
        root: &'a Path,
        user: &'a str,
        names: &[String],
    ) -> Option<Lock<'a>> {
        let path = root.join("graphical.lock");
        let file = match File::create(&path) {
            Ok(file) => file,
            Err(error) => {
                warn!(
                    "could not start {user}'s graphical units: {}: {error}",
                    path.display()
                );
                return None;
            }
        };
        if file.try_lock().is_err() {
            warn!("{user}'s graphical units already belong to another session");
            return None;
        }

        if let Err(error) = write_display(&root.join("graphical.env"), names) {
            warn!("could not write the display's variables for {user}: {error}");
            return None;
        }

        let (out, err) = output();
        let opening = match command(&config.open).stdout(out).stderr(err).spawn() {
            Ok(child) => Some(child),
            Err(error) => {
                warn!("could not start {user}'s graphical units: {error}");
                None
            }
        };
        Some(Lock {
            config,
            root,
            user,
            _file: file,
            opening,
        })
    }

    /// Report a failure to start the units, once. The session goes on without them.
    fn poll(&mut self) {
        let Some(child) = self.opening.as_mut() else {
            return;
        };
        if let Ok(Some(status)) = child.try_wait() {
            self.opening = None;
            if !status.success() {
                let code = status_code(status);
                warn!("starting {}'s graphical units exited {code}", self.user);
            }
        }
    }

    /// Stop the units, and wait for that.
    fn close(mut self, config: &Config) {
        if let Some(mut child) = self.opening.take() {
            if !matches!(child.try_wait(), Ok(Some(_))) {
                // TERM, so that it can leave the supervisor's state in order
                let _ = Command::new(&config.kill)
                    .arg("-TERM")
                    .arg(child.id().to_string())
                    .status();
                reap_within_grace(&mut child, "the start of the graphical units");
            }
        }

        let (out, err) = output();
        match command(&self.config.close).stdout(out).stderr(err).spawn() {
            Ok(mut child) => reap_within_grace(&mut child, "the stop of the graphical units"),
            Err(error) => warn!("could not stop {}'s graphical units: {error}", self.user),
        }
        let _ = fs::remove_file(self.root.join("graphical.env"));
    }
}

/// Write the variables in `names` that are set, as a file a shell can source. Only the user may
/// read it, as with a process's environment.
fn write_display(path: &Path, names: &[String]) -> io::Result<()> {
    // removed first, so that the mode is that of a new file
    let _ = fs::remove_file(path);
    let mut file = File::options()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)?;

    let mut text = Vec::new();
    for name in names.iter().filter(|name| is_name(name)) {
        if let Some(value) = env::var_os(name) {
            text.extend_from_slice(format!("export {name}=").as_bytes());
            text.extend_from_slice(&quoted(value.as_bytes()));
            text.push(b'\n');
        }
    }
    file.write_all(&text)
}

/// A value as one single-quoted shell word.
fn quoted(value: &[u8]) -> Vec<u8> {
    let mut out = vec![b'\''];
    for &byte in value {
        if byte == b'\'' {
            out.extend_from_slice(b"'\\''");
        } else {
            out.push(byte);
        }
    }
    out.push(b'\'');
    out
}

/// Wait for the payload, polling so a failed supervisor is reported when it fails.
fn await_payload(
    config: &Config,
    payload: &mut Child,
    supervisor: Option<&mut Child>,
    mut lock: Option<&mut Lock>,
    user: &str,
) -> i32 {
    let mut asked = None;
    let mut supervisor = supervisor;
    let mut reported = false;

    loop {
        if let Ok(Some(status)) = payload.try_wait() {
            return status_code(status);
        }

        if let Some(child) = supervisor.as_deref_mut() {
            if let Ok(Some(status)) = child.try_wait() {
                if !reported {
                    reported = true;
                    let code = status_code(status);
                    if code != 0 {
                        warn!("the supervisor for {user} exited {code}");
                    }
                }
                // reaped; the session continues without a tree
                supervisor = None;
            }
        }

        if let Some(lock) = lock.as_deref_mut() {
            lock.poll();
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
fn stop_supervisor(config: &Config, user: &UserConfig, name: &str, child: &mut Child) {
    if let Ok(Some(_)) = child.try_wait() {
        // already gone, and already reported by `await_payload` if it mattered
        return;
    }

    match &user.stop {
        Some(argv) => {
            let _ = command(argv).status();
        }
        None => {
            let _ = Command::new(&config.kill)
                .arg(format!("-{}", user.stop_signal))
                .arg(child.id().to_string())
                .status();
        }
    }

    reap_within_grace(child, &format!("the supervisor for {name}"));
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

/// The end of every session: stop the tree, then the bus, let the logger drain, exit with the
/// payload's status.
fn finish(
    config: &Config,
    tree: Option<(&UserConfig, &str, &mut Child)>,
    bus: Option<&mut Child>,
    logger: Option<&mut Child>,
    status: i32,
) -> ! {
    if let Some((user, name, child)) = tree {
        stop_supervisor(config, user, name, child);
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

    // held until this process ends
    let (_supervising, shared) = user.map_or((None, false), |user| supervise(&user.root));

    // before the payload, which may use what the login units provide
    let mut supervisor = user.filter(|_| !shared).and_then(|user| {
        let (out, err) = output();
        match command(&user.supervisor).stdout(out).stderr(err).spawn() {
            Ok(child) => Some(child),
            Err(error) => {
                warn!("could not start the supervisor for {}: {error}", args.user);
                None
            }
        }
    });

    // ends the session, whatever of it has started
    let mut end = |supervisor: &mut Option<Child>, bus: &mut Option<Child>, status: i32| -> ! {
        let tree = user
            .zip(supervisor.as_mut())
            .map(|(user, child)| (user, args.user.as_str(), child));
        finish(&config, tree, bus.as_mut(), logger.as_mut(), status)
    };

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
            end(&mut supervisor, &mut bus, 1);
        }
    };

    let mut names: Vec<String> = DISPLAY_VARIABLES
        .iter()
        .map(|name| name.to_string())
        .collect();
    if let Some(user) = user {
        names.extend(user.variables.keys().cloned());
    }

    if let Some(probe) = &args.session_env {
        match await_session(&config, probe, &mut payload, &payload_argv0) {
            Ok(exported) => names.extend(exported),
            Err(status) => end(&mut supervisor, &mut bus, status),
        }
    }

    // after readiness, so the units get what `--session-env` printed
    let mut lock = user
        .filter(|_| (supervisor.is_some() || shared) && has_display())
        .and_then(|user| Lock::open(user.graphical.as_ref()?, &user.root, &args.user, &names));

    let status = await_payload(
        &config,
        &mut payload,
        supervisor.as_mut(),
        lock.as_mut(),
        &args.user,
    );

    // the session is over
    if let Some(lock) = lock {
        lock.close(&config);
    }
    end(&mut supervisor, &mut bus, status);
}
