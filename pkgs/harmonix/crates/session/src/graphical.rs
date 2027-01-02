//! Runs a graphical session's payload, a compositor or window manager, and ties the user's
//! graphical units to it. What a session entry runs.
//!
//! The login it is in came through PAM, which gave it the user's variables, their session bus and
//! their service manager; see main.rs. What only this process can know is when there is a display,
//! which one, and when it is gone:
//!
//!   1. start the payload
//!   2. with `--wayland`, wait for the payload's own socket
//!   3. have the manager open the lock on the user's graphical units, with the display's variables
//!   4. wait for the payload, have the lock closed, and exit with the payload's status
//!
//! What is left of the session then is killed when PAM closes it.

use harmonix_session::{
    cgroup, command, drain_logger, expand, has_display, login, manager, output, send, start,
    start_logger, status_code, usage, warning, Account, Config, CONFIG_DIR, PENDING, POLL,
    STOP_GRACE,
};
use std::collections::HashSet;
use std::env;
use std::ffi::{c_void, OsString};
use std::fs;
use std::io::{ErrorKind, Read};
use std::net::Shutdown;
use std::os::fd::AsRawFd;
use std::os::unix::fs::MetadataExt;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::{Child, Command};
use std::sync::atomic::Ordering;
use std::thread::sleep;

/// How long the payload may take to have a display before a warning, in polls. The wait itself is
/// unbounded; it ends when the payload exits.
const READY_REPORT_AFTER: u32 = 300;

/// how long the graphical units have to stop, in polls
const CLOSE_GRACE: u32 = 150;

/// What graphical units are told of the session, besides the user's `sessionVariables`. Their
/// supervisor was running before any of it was known.
const DISPLAY_VARIABLES: [&str; 10] = [
    "WAYLAND_DISPLAY",
    "DISPLAY",
    "XAUTHORITY",
    "DBUS_SESSION_BUS_ADDRESS",
    "XDG_CURRENT_DESKTOP",
    "XDG_SESSION_DESKTOP",
    "XDG_SESSION_TYPE",
    "XDG_SESSION_ID",
    "XDG_SEAT",
    "XDG_VTNR",
];

const SOL_SOCKET: i32 = 1;
const SO_PEERCRED: i32 = 17;

extern "C" {
    fn getsockopt(fd: i32, level: i32, name: i32, value: *mut c_void, length: *mut u32) -> i32;
}

#[derive(Default)]
struct Args {
    /// whether the payload makes a wayland socket, to wait for
    wayland: bool,
    /// the name the user's logger gets as `%n`, or None to leave output where it was
    log: Option<String>,
    payload: Vec<OsString>,
}

fn parse_args() -> Args {
    let mut parsed = Args::default();
    let mut args = env::args_os().skip(1);
    while let Some(arg) = args.next() {
        match arg.to_string_lossy().as_ref() {
            "--wayland" => parsed.wayland = true,
            "--log" => match args.next() {
                Some(name) => parsed.log = Some(name.to_string_lossy().into_owned()),
                None => usage("--log needs a name"),
            },
            "--" => {
                parsed.payload.extend(args);
                break;
            }
            other => usage(&format!("unrecognised argument {other}")),
        }
    }
    if parsed.payload.is_empty() {
        usage("nothing to run");
    }
    parsed
}

/// The process listening on a socket: the one that called listen(2), from the kernel.
fn listener(stream: &UnixStream) -> Option<u32> {
    // struct ucred: pid, uid, gid
    let mut credentials = [0u32; 3];
    let mut length = 12u32;
    // SAFETY: the buffer is as long as `length` says
    let result = unsafe {
        getsockopt(
            stream.as_raw_fd(),
            SOL_SOCKET,
            SO_PEERCRED,
            credentials.as_mut_ptr().cast(),
            &mut length,
        )
    };
    (result == 0 && credentials[0] != 0).then_some(credentials[0])
}

fn parent(pid: u32) -> Option<u32> {
    let stat = fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    stat.rsplit_once(')')?
        .1
        .split_whitespace()
        .nth(1)?
        .parse()
        .ok()
}

/// Whether `pid` is the payload or comes from it: below it, or, if its parent is gone, in this
/// session's cgroup.
fn is_ours(pid: u32, payload: u32) -> bool {
    let mut ancestor = pid;
    while ancestor > 1 {
        if ancestor == payload {
            return true;
        }
        match parent(ancestor) {
            Some(next) => ancestor = next,
            None => break,
        }
    }
    cgroup::session()
        .zip(cgroup::of(pid))
        .is_some_and(|(session, other)| other.starts_with(&format!("{session}/")))
}

/// The name of the payload's wayland socket, once it listens. Compositors take the first free
/// `wayland-N`, and the user may have another session, so each is asked whose it is. `others`:
/// sockets that were not ours, not to be asked again.
fn wayland_socket(payload: u32, others: &mut HashSet<(String, u64)>) -> Option<String> {
    let runtime = env::var_os("XDG_RUNTIME_DIR")?;
    let mut sockets: Vec<(String, u64)> = fs::read_dir(&runtime)
        .ok()?
        .flatten()
        .filter_map(|entry| {
            let name = entry.file_name().into_string().ok()?;
            // not its lock file
            (name.starts_with("wayland-") && !name.contains('.'))
                .then_some((name, entry.metadata().ok()?.ino()))
        })
        .filter(|socket| !others.contains(socket))
        .collect();
    sockets.sort();

    for socket in sockets {
        match UnixStream::connect(Path::new(&runtime).join(&socket.0)) {
            Ok(stream) => {
                if listener(&stream).is_some_and(|pid| is_ours(pid, payload)) {
                    return Some(socket.0);
                }
                others.insert(socket);
            }
            // bound and not listening yet, or left by a compositor that is gone
            Err(error) if error.kind() == ErrorKind::ConnectionRefused => {}
            Err(_) => {
                others.insert(socket);
            }
        }
    }
    None
}

/// The payload, and the signals to pass on to it: the session ends the usual way, by the payload
/// exiting. One still running a grace period later is killed.
struct Payload {
    child: Child,
    /// polls since the first signal was passed on
    asked: Option<u32>,
}

impl Payload {
    /// One poll. Returns the payload's status once it has exited.
    fn poll(&mut self) -> Option<i32> {
        if let Ok(Some(status)) = self.child.try_wait() {
            return Some(status_code(status));
        }

        let signum = PENDING.swap(0, Ordering::SeqCst);
        if signum != 0 {
            send(self.child.id(), signum);
            self.asked.get_or_insert(0);
        }
        if let Some(waited) = &mut self.asked {
            *waited += 1;
            if *waited == STOP_GRACE {
                warning!("the session did not end on its signal; killing it");
                let _ = self.child.kill();
            }
        }
        sleep(POLL);
        None
    }

    /// Wait for the payload's socket, and return its name, or the payload's status if it exits
    /// first.
    fn await_socket(&mut self) -> Result<String, i32> {
        let mut others = HashSet::new();
        let mut waited = 0u32;
        loop {
            if let Some(socket) = wayland_socket(self.child.id(), &mut others) {
                return Ok(socket);
            }
            if let Some(status) = self.poll() {
                warning!("the session exited before it had a display");
                return Err(status);
            }
            waited += 1;
            if waited == READY_REPORT_AFTER {
                warning!("still waiting for the session's wayland socket after 30s");
            }
        }
    }
}

/// The lock on a user's graphical units, held by the session they belong to. Released if this
/// process dies.
struct Lock(UnixStream);

impl Lock {
    fn open(root: &Path, names: &[String]) -> Option<Lock> {
        match manager::request(root, &manager::graphical_request(names)) {
            Ok(Some((stream, _))) => Some(Lock(stream)),
            Ok(None) => {
                warning!("the service manager did not start the graphical units");
                None
            }
            Err(()) => {
                warning!("the graphical units already belong to another session");
                None
            }
        }
    }

    /// Have the units stopped, and wait for that: the manager closes its end when they are.
    fn close(mut self) {
        let _ = self.0.shutdown(Shutdown::Write);
        let _ = self.0.set_read_timeout(Some(POLL * CLOSE_GRACE));
        if !matches!(self.0.read(&mut [0]), Ok(0)) {
            warning!("the graphical units did not stop in time");
        }
    }
}

/// Tell the bus the variables in `names` that are set, for what it starts from now on: it was
/// running before the session was.
fn tell_bus(config: &Config, names: &[String]) {
    let set: Vec<&String> = names
        .iter()
        .filter(|name| name.as_str() != "DBUS_SESSION_BUS_ADDRESS")
        .filter(|name| env::var_os(name).is_some())
        .collect();
    if let Some(argv) = config.bus_environment.as_ref().filter(|_| !set.is_empty()) {
        let (out, err) = output();
        let _ = command(argv).args(set).stdout(out).stderr(err).status();
    }
}

fn main() {
    start("harmonix-graphical-session");
    let args = parse_args();

    let config = match Config::load(Path::new(CONFIG_DIR)) {
        Ok(config) => config,
        Err(error) => {
            warning!("could not read {CONFIG_DIR}: {error}");
            std::process::exit(1);
        }
    };
    let account = Account::current();
    let user = account
        .as_ref()
        .and_then(|account| config.users.get(&account.name));

    // before anything else starts, so this program's own warnings go to the log too
    let mut logger = args
        .log
        .as_deref()
        .zip(user.and_then(|user| user.log.as_deref()))
        .and_then(|(name, argv)| start_logger(argv, name));

    if let Some(account) = &account {
        login::note_graphical(&account.name);
    }

    let mut names: Vec<String> = DISPLAY_VARIABLES.map(String::from).into();
    let mut root = None;
    if let Some(user) = user {
        names.extend(user.variables.keys().cloned());
        // PAM set them, but for those it cannot, or where the display manager dropped them
        for (name, value) in &user.variables {
            if env::var_os(name).is_none() {
                env::set_var(name, expand(value));
            }
        }

        match manager::attach(&user.root) {
            Some(bus) => {
                if !bus.is_empty() {
                    env::set_var("DBUS_SESSION_BUS_ADDRESS", bus);
                }
                root = Some(&user.root);
                // before the payload, which may have the bus start things before there is a
                // display
                tell_bus(&config, &names);
            }
            None => warning!("no service manager: this login did not go through PAM, or it failed"),
        }
    }

    // a user without a manager gets a bus that lasts as long as the payload
    let mut argv: Vec<OsString> = Vec::new();
    if env::var_os("DBUS_SESSION_BUS_ADDRESS").is_none() {
        argv.extend(config.bus_run.iter().flatten().map(OsString::from));
    }
    argv.extend(args.payload);

    let (out, err) = output();
    let status = match Command::new(&argv[0])
        .args(&argv[1..])
        .stdout(out)
        .stderr(err)
        .spawn()
    {
        Ok(child) => session(
            &config,
            root.map(|root| root.as_path()),
            Payload { child, asked: None },
            args.wayland,
            &names,
        ),
        Err(error) => {
            warning!("could not run {}: {error}", argv[0].to_string_lossy());
            1
        }
    };

    if let Some(logger) = &mut logger {
        drain_logger(logger);
    }
    std::process::exit(status);
}

/// From the payload's start to its exit. `root`: the user's, when they have a manager.
fn session(
    config: &Config,
    root: Option<&Path>,
    mut payload: Payload,
    wayland: bool,
    names: &[String],
) -> i32 {
    let mut lock = None;
    if let Some(root) = root {
        if wayland {
            match payload.await_socket() {
                Ok(socket) => env::set_var("WAYLAND_DISPLAY", socket),
                Err(status) => return status,
            }
        }
        if has_display() {
            lock = Lock::open(root, names);
            // not the display of a session that has to do without the units
            if lock.is_some() {
                tell_bus(config, names);
            }
        }
    }

    let status = loop {
        if let Some(status) = payload.poll() {
            break status;
        }
    };
    if let Some(lock) = lock {
        lock.close();
    }
    status
}
