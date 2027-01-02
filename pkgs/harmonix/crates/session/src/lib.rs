//! What `harmonix-session` and `harmonix-graphical-session` share.
//!
//! `harmonix-session` is a user's login: PAM runs it when a session opens and closes. It starts
//! the user's service manager, which owns their session bus and units. See main.rs.
//! `harmonix-graphical-session` runs a compositor in such a session. See graphical.rs.
//!
//! No shell runs, so configuration values cannot execute anything; see `expand`. The
//! configuration is a directory of files written by modules/providers/services/users.nix.

use std::collections::BTreeMap;
use std::env;
use std::ffi::{c_void, OsStr};
use std::fs::{self, File};
use std::io::{self, PipeWriter, Write};
use std::os::fd::OwnedFd;
use std::os::unix::process::ExitStatusExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitStatus, Stdio};
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::{Mutex, OnceLock};
use std::thread::sleep;
use std::time::Duration;

/// the generated configuration
pub const CONFIG_DIR: &str = "/etc/harmonix/session";

/// what each user's logins leave for their service manager; see login.rs
pub const STATE: &str = "/run/harmonix-sessions";

pub const POLL: Duration = Duration::from_millis(100);

/// how long a supervisor has to stop before SIGKILL, in polls
pub const STOP_GRACE: u32 = 50;

/// how long to wait for the logger to drain; a payload's last lines say why it died
const DRAIN_GRACE: u32 = 10;

/// where output goes, if not where it was: a logger's pipe, or the console. `warn` too.
static LOG: Mutex<Option<File>> = Mutex::new(None);

/// what `warn` calls this program
static PROGRAM: OnceLock<&str> = OnceLock::new();

/// the last of SIGHUP, SIGINT and SIGTERM this process received and has not yet passed on
pub static PENDING: AtomicI32 = AtomicI32::new(0);

/// a descriptor the signal handler writes a byte to, or -1
pub static WAKE: AtomicI32 = AtomicI32::new(-1);

// the same numbers on Linux and FreeBSD
const SIGHUP: i32 = 1;
const SIGINT: i32 = 2;
const SIGQUIT: i32 = 3;
pub const SIGKILL: i32 = 9;
pub const SIGTERM: i32 = 15;

extern "C" {
    // libc's, which std links already
    fn signal(signum: i32, handler: usize) -> usize;
    fn write(fd: i32, buffer: *const c_void, count: usize) -> isize;
    fn kill(pid: i32, signum: i32) -> i32;
}

extern "C" fn on_signal(signum: i32) {
    PENDING.store(signum, Ordering::SeqCst);
    let fd = WAKE.load(Ordering::SeqCst);
    if fd >= 0 {
        // SAFETY: write(2) is async-signal-safe, and the buffer is one byte
        unsafe {
            write(fd, b"!".as_ptr().cast(), 1);
        }
    }
}

/// Catch what ends a session from outside: a hangup, ^C, or the display manager's TERM. Left
/// alone, they would end this process and leave the session half done.
pub fn start(program: &'static str) {
    let _ = PROGRAM.set(program);
    for signum in [SIGHUP, SIGINT, SIGTERM] {
        // SAFETY: the handler only uses atomics and write(2)
        unsafe {
            signal(signum, on_signal as extern "C" fn(i32) as usize);
        }
    }
    // A shell ignores it in what it starts in the background, and every unit would inherit that.
    // SAFETY: 0 is SIG_DFL
    unsafe {
        signal(SIGQUIT, 0);
    }
}

/// Send a signal. Quiet when the process is gone.
pub fn send(pid: u32, signum: i32) {
    if let Ok(pid) = i32::try_from(pid) {
        if pid > 1 {
            // SAFETY: a plain system call
            unsafe {
                kill(pid, signum);
            }
        }
    }
}

pub fn warn(args: std::fmt::Arguments) {
    let line = format!("{}: {args}\n", PROGRAM.get().unwrap_or(&"harmonix"));

    if let Ok(log) = LOG.lock() {
        if let Some(mut writer) = log.as_ref() {
            let _ = writer.write_all(line.as_bytes());
            return;
        }
    }

    let _ = io::stderr().write_all(line.as_bytes());
}

#[macro_export]
macro_rules! warning {
    ($($arg:tt)*) => { $crate::warn(format_args!($($arg)*)) };
}

pub mod broker;
pub mod cgroup;
pub mod login;
pub mod manager;

/// what the system knows about one user's tree.
pub struct UserConfig {
    /// the argv that supervises the user's units, run as the user
    pub supervisor: Vec<String>,
    /// the user's directory, for the manager's socket and the display's variables
    pub root: PathBuf,
    /// the signal that asks the supervisor to stop (`supervisor.stopSignal`)
    pub stop_signal: String,
    /// what stops it, if not a signal; see `supervisor.stop`
    pub stop: Option<Vec<String>>,
    /// the user's logger argv (`users.<name>.log.command`), `%n` not yet substituted
    pub log: Option<Vec<String>>,
    /// the user's `sessionVariables`, not yet expanded, in a stable order
    pub variables: BTreeMap<String, String>,
    /// the lock on the user's graphical units, or None when they have none
    pub graphical: Option<GraphicalConfig>,
}

/// how to start and stop a user's graphical units
pub struct GraphicalConfig {
    /// the argv that starts them, once the supervisor is up
    pub open: Vec<String>,
    /// the argv that stops them
    pub close: Vec<String>,
}

impl GraphicalConfig {
    fn load(dir: &Path) -> Option<GraphicalConfig> {
        Some(GraphicalConfig {
            open: read_argv(&dir.join("open"))?,
            close: read_argv(&dir.join("close"))?,
        })
    }
}

pub struct Config {
    /// `kill`, by store path: it knows signals by name
    pub kill: PathBuf,
    /// the session bus daemon argv, or None without dbus. From the configuration, not PATH.
    pub bus: Option<Vec<String>>,
    /// tells the bus the environment of what it starts
    pub bus_environment: Option<Vec<String>>,
    pub users: BTreeMap<String, UserConfig>,
    /// runs a command with a session bus of its own, for a session without a manager
    pub bus_run: Option<Vec<String>>,
    /// runs a command as a user, by uid
    pub setpriv: PathBuf,
    /// starts a user's manager outside the login, with `%u` for their name, or None to fork it
    pub start: Option<Vec<String>>,
    /// how long a manager outlives the last session, in seconds
    pub stop_delay: u64,
    /// what to do with a session's cgroup, or None where that is the init's business
    pub cgroups: Option<cgroup::Sessions>,
    /// whether the runtime directory goes by pam_rundir's count; see login.rs
    pub rundir_count: bool,
}

/// A file's contents without the trailing newline, or None if missing (distinct from empty).
pub fn read_field(path: &Path) -> Option<String> {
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
    pub fn load(dir: &Path) -> io::Result<Config> {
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
            bus_environment: read_argv(&dir.join("bus-environment")),
            users,
            bus_run: read_argv(&dir.join("bus-run")),
            setpriv: read_field(&dir.join("setpriv")).unwrap_or_default().into(),
            start: read_argv(&dir.join("start")),
            stop_delay: read_field(&dir.join("stop-delay"))
                .and_then(|delay| delay.parse().ok())
                .unwrap_or(0),
            cgroups: cgroup::Sessions::load(dir),
            rundir_count: dir.join("rundir-count").exists(),
        })
    }
}

/// A line of /etc/passwd.
pub struct Account {
    pub name: String,
    pub uid: u32,
    pub gid: u32,
    pub home: String,
    pub shell: String,
}

impl Account {
    fn find(is: impl Fn(&Account) -> bool) -> Option<Account> {
        fs::read_to_string("/etc/passwd")
            .ok()?
            .lines()
            .filter_map(|line| {
                let fields: Vec<&str> = line.split(':').collect();
                Some(Account {
                    name: fields.first()?.to_string(),
                    uid: fields.get(2)?.parse().ok()?,
                    gid: fields.get(3)?.parse().ok()?,
                    home: fields.get(5)?.to_string(),
                    shell: fields.get(6)?.to_string(),
                })
            })
            .find(is)
    }

    pub fn named(name: &str) -> Option<Account> {
        Account::find(|account| account.name == name)
    }

    /// The user this process runs as. From the real uid, not `$USER`, which may be stale.
    pub fn current() -> Option<Account> {
        let status = fs::read_to_string("/proc/self/status").ok()?;
        let uid = status
            .lines()
            .find_map(|line| line.strip_prefix("Uid:"))?
            .split_whitespace()
            .next()?
            .parse()
            .ok()?;
        Account::find(|account: &Account| account.uid == uid)
    }

    /// a command that runs `program` as this user
    pub fn command(&self, config: &Config, program: &OsStr) -> Command {
        let mut command = Command::new(&config.setpriv);
        command
            .arg(format!("--reuid={}", self.uid))
            .arg(format!("--regid={}", self.gid))
            .args(["--init-groups", "--"])
            .arg(program)
            .env("HOME", &self.home)
            .env("USER", &self.name)
            .env("LOGNAME", &self.name)
            .env("SHELL", &self.shell);
        command
    }
}

pub fn usage(message: &str) -> ! {
    warning!("{message}");
    std::process::exit(2);
}

/// Substitute variable references in a session variable's value.
///
/// Recognises `$NAME`, `${NAME}`, `${NAME:+text}` and `${NAME:-text}`, as in a shell. Anything
/// else is literal, so `$(cmd)` is text. Unset is empty. Variables are set in order, so a
/// reference sees earlier ones.
///
/// Needed for `SSH_AUTH_SOCK=$XDG_RUNTIME_DIR/ssh-agent` and environment.d(5)'s
/// `${XDG_CONFIG_DIRS:+:$XDG_CONFIG_DIRS}`.
pub fn expand(input: &str) -> String {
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

pub fn is_name(name: &str) -> bool {
    !name.is_empty()
        && name
            .bytes()
            .enumerate()
            .all(|(i, b)| is_name_byte(b, i == 0))
}

/// A command from an argv. No shell, so a redirection or pipe is a literal argument.
pub fn command(argv: &[String]) -> Command {
    let mut c = Command::new(&argv[0]);
    c.args(&argv[1..]);
    c
}

/// the status a process exited with, as a shell would report it: a signal becomes 128 + n.
pub fn status_code(status: ExitStatus) -> i32 {
    status
        .code()
        .unwrap_or_else(|| 128 + status.signal().unwrap_or(0))
}

/// Whether the session has a display. An empty variable is an unset one.
pub fn has_display() -> bool {
    ["WAYLAND_DISPLAY", "DISPLAY"]
        .iter()
        .any(|name| env::var_os(name).is_some_and(|value| !value.is_empty()))
}

/// A value as one single-quoted shell word.
pub fn quoted(value: &[u8]) -> Vec<u8> {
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

/// Wait for a child asked to stop, killing it after the grace period.
pub fn reap_within_grace(child: &mut Child, what: &str) {
    let mut waited = 0u32;
    while waited < STOP_GRACE {
        if let Ok(Some(_)) = child.try_wait() {
            return;
        }
        sleep(POLL);
        waited += 1;
    }

    warning!("{what} did not stop; killing it");
    let _ = child.kill();
    let _ = child.wait();
}

/// Write a file only its owner may read, as with a process's environment.
pub fn write_private(path: &Path, contents: &[u8]) -> io::Result<()> {
    use std::os::unix::fs::OpenOptionsExt;

    // beside it, then renamed: a reader sees the old or the new, and the mode is a new file's
    let mut new = path.as_os_str().to_owned();
    new.push(format!(".{}", std::process::id()));
    let _ = fs::remove_file(&new);
    File::options()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&new)?
        .write_all(contents)?;
    fs::rename(&new, path)
}

/// Send this program's output, and that of what it starts, to `file`.
pub fn log_to(file: File) {
    if let Ok(mut log) = LOG.lock() {
        *log = Some(file);
    }
}

/// stdout and stderr for a child: where `log_to` said, otherwise inherited.
pub fn output() -> (Stdio, Stdio) {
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

/// Start the user's logger, `%n` replaced with `name`, and log to it. It runs as this process
/// does: as the user.
pub fn start_logger(argv: &[String], name: &str) -> Option<Child> {
    let start = || -> io::Result<(PipeWriter, Child)> {
        let argv: Vec<String> = argv.iter().map(|arg| arg.replace("%n", name)).collect();
        let (reader, writer) = io::pipe()?;
        let child = command(&argv).stdin(Stdio::from(reader)).spawn()?;
        Ok((writer, child))
    };
    match start() {
        Ok((writer, child)) => {
            log_to(File::from(OwnedFd::from(writer)));
            Some(child)
        }
        Err(error) => {
            warning!("could not start the logger: {error}");
            None
        }
    }
}

/// Close this process's end of the logger's pipe and give the logger a moment to finish. It ends
/// when the last writer closes. Bounded: a bus-activated process may still hold the pipe. Not
/// killed after: it finishes on its own once that process ends.
pub fn drain_logger(child: &mut Child) {
    if let Ok(mut log) = LOG.lock() {
        log.take();
    }

    let mut waited = 0u32;
    while !matches!(child.try_wait(), Ok(Some(_))) && waited < DRAIN_GRACE {
        sleep(POLL);
        waited += 1;
    }
}
