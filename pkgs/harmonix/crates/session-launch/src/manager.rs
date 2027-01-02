//! A user's service manager: one per user, whatever the number of their sessions.
//!
//! It owns the session bus and the supervisor of the user's units, and runs for as long as the
//! user has a session: one PAM opened, which leaves a file in `SESSIONS` (see
//! modules/providers/services/login.nix), or one connected to its socket. It stops `--linger`
//! seconds after the last.
//!
//! The socket takes one request per connection, which lasts as long as the connection does:
//!
//!   session                 count this connection as a session
//!   graphical <cgroup> <n>  open the lock on the graphical units, whose environment is the n
//!                           bytes that follow, and close it when the client's end closes. Only
//!                           one connection may have it.
//!
//! The answer is `ok <bus address>` or `busy `.

use crate::{
    command, expand, output, quoted, read_field, reap_within_grace, session_path, start_bus,
    start_logger, status_code, stop_bus, stop_supervisor, Config, UserConfig, LOG, PENDING,
};
use std::collections::HashSet;
use std::env;
use std::fs::{self, File};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::Shutdown;
use std::os::fd::IntoRawFd;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::sync::atomic::Ordering;
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError, Sender};
use std::thread;
use std::time::{Duration, Instant};

/// what PAM knows of each user's sessions, and the broker's socket
pub const STATE: &str = "/run/harmonix-user-sessions";

/// How long a client waits for an answer. The manager gives it once its bus is up, or, if it was
/// stopping, once it has started again. A client that gave up sooner would only ask again, and to
/// the manager each time is a session that ended.
const ANSWER: Duration = Duration::from_secs(15);

/// how long the manager waits for a request
const REQUEST: Duration = Duration::from_secs(1);

/// How often to look for a session that ended without saying so. One that ends the usual way
/// wakes the manager.
const CHECK: Duration = Duration::from_secs(10);

/// how often to look at a process that has just started
const WATCH: Duration = Duration::from_millis(200);

/// how long a new manager waits for its first session
const FIRST: Duration = Duration::from_secs(10);

const ESRCH: i32 = 3;

extern "C" {
    fn kill(pid: i32, signum: i32) -> i32;
}

fn socket(root: &Path) -> PathBuf {
    root.join("manager.sock")
}

/// Ask the user's manager for `request`. Returns the connection and the bus's address, or None
/// when there is no manager or it is stopping, and Err when another session has what was asked.
pub fn request(root: &Path, request: &[u8]) -> Result<Option<(UnixStream, String)>, ()> {
    let ask = || -> io::Result<(UnixStream, String)> {
        let mut stream = UnixStream::connect(socket(root))?;
        stream.set_read_timeout(Some(ANSWER))?;
        stream.write_all(request)?;
        let mut answer = String::new();
        BufReader::new(&stream).read_line(&mut answer)?;
        Ok((stream, answer))
    };
    match ask() {
        // the address is empty without dbus
        Ok((stream, answer)) => match answer.strip_suffix('\n').and_then(|a| a.split_once(' ')) {
            Some(("ok", bus)) => Ok(Some((stream, bus.to_string()))),
            Some(("busy", _)) => Err(()),
            _ => Ok(None),
        },
        Err(_) => Ok(None),
    }
}

/// Whether the user's manager is up and takes sessions.
pub fn attach(root: &Path) -> bool {
    matches!(request(root, b"session\n"), Ok(Some(_)))
}

/// Have the manager look at the sessions, without waiting for it: one that came and went.
pub fn wake(root: &Path) -> bool {
    UnixStream::connect(socket(root)).is_ok_and(|mut stream| stream.write_all(b"session\n").is_ok())
}

enum Ask {
    Session,
    Graphical {
        cgroup: Option<String>,
        environment: Vec<u8>,
    },
}

enum Event {
    Request(u64, Ask, UnixStream),
    Gone(u64),
    Signal,
}

/// Read one connection's request, pass it on, and say when the client is gone.
fn listen_to(id: u64, stream: UnixStream, events: &Sender<Event>) -> io::Result<()> {
    stream.set_read_timeout(Some(REQUEST))?;
    let mut reader = BufReader::new(stream.try_clone()?);
    let mut line = String::new();
    reader.by_ref().take(4096).read_line(&mut line)?;

    let words: Vec<&str> = line.split_whitespace().collect();
    let ask = match words[..] {
        ["session"] => Ask::Session,
        ["graphical", cgroup, length] => {
            let length = length.parse().map_err(io::Error::other)?;
            let mut environment = Vec::new();
            reader.by_ref().take(length).read_to_end(&mut environment)?;
            Ask::Graphical {
                cgroup: (cgroup != "-").then(|| cgroup.to_string()),
                environment,
            }
        }
        _ => return Ok(()),
    };

    stream.set_read_timeout(None)?;
    if events.send(Event::Request(id, ask, stream)).is_err() {
        return Ok(());
    }
    // nothing more is expected: this returns when the client closes its end
    let _ = io::copy(&mut reader, &mut io::sink());
    drop(reader);
    let _ = events.send(Event::Gone(id));
    Ok(())
}

fn listen(listener: UnixListener, events: Sender<Event>) {
    for (id, stream) in (0..).zip(listener.incoming()) {
        let Ok(stream) = stream else {
            thread::sleep(WATCH);
            continue;
        };
        let events = events.clone();
        thread::spawn(move || {
            let _ = listen_to(id, stream, &events);
        });
    }
}

/// the lock on the graphical units, while a session has it open
struct Graphical {
    id: u64,
    stream: UnixStream,
    /// the command starting the units, until it is done
    opening: Option<Child>,
    /// whether the bus went to the session's cgroup
    moved_bus: bool,
}

/// why a tree is stopped
#[derive(PartialEq)]
enum Stop {
    /// told to, or there is no session left
    Ended,
    /// the runtime directory is another one: what the tree had in the old one is gone
    Replaced,
}

struct Manager<'a> {
    config: &'a Config,
    user: &'a UserConfig,
    name: &'a str,
    linger: Duration,
    /// the connections that count as sessions
    sessions: HashSet<u64>,
    graphical: Option<Graphical>,
    /// asked, and not yet answered
    waiting: Vec<(u64, Ask, UnixStream)>,
    /// whether there has been a session yet
    seen: bool,
    signalled: bool,
}

pub fn run(config: &Config, name: &str, linger: u64, log: Option<&str>) -> i32 {
    let Some(user) = config.users.get(name) else {
        warn!("no service tree is declared for {name}");
        return 1;
    };

    // one per user. Held until this process ends.
    let _lock = match File::create(user.root.join("manager.lock")) {
        Ok(file) if file.try_lock().is_ok() => file,
        Ok(_) => return 0,
        Err(error) => {
            warn!("{}: {error}", user.root.join("manager.lock").display());
            return 1;
        }
    };

    if let Some(home) = env::var_os("HOME") {
        let _ = env::set_current_dir(home);
    }

    let logger = log.zip(user.log.as_deref()).and_then(|(log, argv)| {
        let (writer, child) = start_logger(argv, log)
            .map_err(|error| warn!("could not start the logger for {name}: {error}"))
            .ok()?;
        *LOG.lock().ok()? = Some(writer);
        Some(child)
    });

    for (variable, value) in &user.variables {
        env::set_var(variable, expand(value));
    }

    let path = socket(&user.root);
    let _ = fs::remove_file(&path);
    let listener = match UnixListener::bind(&path) {
        Ok(listener) => listener,
        Err(error) => {
            warn!("{}: {error}", path.display());
            return 1;
        }
    };
    let (events, received) = channel();
    {
        let events = events.clone();
        thread::spawn(move || listen(listener, events));
    }
    if let Ok((mut reader, writer)) = UnixStream::pair() {
        crate::WAKE.store(writer.into_raw_fd(), Ordering::SeqCst);
        thread::spawn(move || {
            while reader.read_exact(&mut [0]).is_ok() {
                let _ = events.send(Event::Signal);
            }
        });
    }

    let mut manager = Manager {
        config,
        user,
        name,
        linger: Duration::from_secs(linger),
        sessions: HashSet::new(),
        graphical: None,
        waiting: Vec::new(),
        seen: false,
        signalled: false,
    };

    loop {
        let stop = manager.tree(&received);
        // a session may have come while the tree stopped
        while let Ok(event) = received.try_recv() {
            manager.take(event);
        }
        if manager.signalled || (stop == Stop::Ended && !manager.live()) {
            break;
        }
    }

    let _ = fs::remove_file(&path);
    if let Some(mut logger) = logger {
        crate::drain_logger(&mut logger);
    }
    0
}

impl Manager<'_> {
    /// Run the bus and the supervisor until there is no more use for them.
    fn tree(&mut self, events: &Receiver<Event>) -> Stop {
        let runtime = runtime_dir();
        let socket = runtime.as_deref().unwrap_or(&self.user.root).join("bus");
        let mut bus = self
            .config
            .bus
            .as_deref()
            .and_then(|argv| start_bus(argv, "unix:path=", &socket));
        let own = runtime.as_deref().and_then(identity);

        // for a supervisor that pid 1 starts, and so does not inherit it: systemd's
        let all: Vec<String> = env::vars_os()
            .filter_map(|(name, _)| name.into_string().ok())
            .collect();
        if let Err(error) = write_private(&self.user.root.join("login.env"), &shell_exports(&all)) {
            warn!("could not write the environment of {}: {error}", self.name);
        }

        let (out, err) = output();
        let mut supervisor = command(&self.user.supervisor)
            .stdout(out)
            .stderr(err)
            .spawn()
            .map_err(|error| warn!("could not start the supervisor for {}: {error}", self.name))
            .ok();

        let started = Instant::now();
        let mut idle: Option<Instant> = None;

        let stop = loop {
            // Whether the runtime directory is still the one the tree started in: its session
            // manager may remove it with the last session, and make another for the next.
            let now = runtime.as_deref().and_then(identity);
            let gone = now != own || (own.is_some() && bus.is_some() && !socket.exists());
            if gone && now.is_some() && self.live() {
                break Stop::Replaced;
            }

            for (id, ask, stream) in std::mem::take(&mut self.waiting) {
                self.answer(id, ask, stream, bus.as_ref());
            }

            if let Some(child) = supervisor.as_mut() {
                if let Ok(Some(status)) = child.try_wait() {
                    let code = status_code(status);
                    if code != 0 {
                        warn!("the supervisor for {} exited {code}", self.name);
                    }
                    // the session goes on without a tree
                    supervisor = None;
                }
            }
            if let Some(graphical) = self.graphical.as_mut() {
                graphical.poll(self.name);
            }

            let mut wait = CHECK;
            if self.live() {
                self.seen = true;
                idle = None;
            } else {
                let limit = if self.seen { self.linger } else { FIRST };
                let idle = idle.get_or_insert_with(Instant::now).elapsed();
                if idle >= limit || gone {
                    break Stop::Ended;
                }
                wait = limit - idle;
            }
            let opening = self.graphical.as_ref().is_some_and(|g| g.opening.is_some());
            if opening || (supervisor.is_some() && started.elapsed() < CHECK) {
                wait = wait.min(WATCH);
            }

            match events.recv_timeout(wait) {
                Ok(event) => {
                    if let Some(graphical) = self.take(event) {
                        self.close(graphical, bus.as_ref());
                    }
                }
                Err(RecvTimeoutError::Timeout) => {}
                Err(RecvTimeoutError::Disconnected) => break Stop::Ended,
            }
            if self.signalled {
                break Stop::Ended;
            }
        };

        if let Some(graphical) = self.graphical.take() {
            self.close(graphical, bus.as_ref());
        }
        if let Some(child) = supervisor.as_mut() {
            stop_supervisor(self.config, self.user, self.name, child);
        }
        if let Some(child) = bus.as_mut() {
            stop_bus(self.config, child);
            env::remove_var("DBUS_SESSION_BUS_ADDRESS");
        }
        stop
    }

    /// Note an event. Returns the lock when the session that had it is gone, to be closed.
    fn take(&mut self, event: Event) -> Option<Graphical> {
        match event {
            Event::Request(id, ask, stream) => self.waiting.push((id, ask, stream)),
            Event::Gone(id) => {
                self.sessions.remove(&id);
                self.waiting.retain(|(waiting, ..)| *waiting != id);
                if self.graphical.as_ref().is_some_and(|g| g.id == id) {
                    return self.graphical.take();
                }
            }
            Event::Signal => self.signalled |= PENDING.swap(0, Ordering::SeqCst) != 0,
        }
        None
    }

    /// Whether the user has a session, as far as this manager can tell.
    fn live(&self) -> bool {
        !self.sessions.is_empty()
            || self.graphical.is_some()
            || !self.waiting.is_empty()
            || pam_session(self.name)
    }

    fn answer(&mut self, id: u64, ask: Ask, mut stream: UnixStream, bus: Option<&Child>) {
        if let Ask::Graphical {
            cgroup,
            environment,
        } = ask
        {
            if self.graphical.is_some() {
                let _ = stream.write_all(b"busy \n");
                return;
            }
            let Some((opening, moved_bus)) = self.open(cgroup, &environment, bus) else {
                return;
            };
            let Ok(kept) = stream.try_clone() else {
                return;
            };
            self.graphical = Some(Graphical {
                id,
                stream: kept,
                opening,
                moved_bus,
            });
        } else {
            self.sessions.insert(id);
        }

        let bus = env::var("DBUS_SESSION_BUS_ADDRESS").unwrap_or_default();
        let _ = stream.write_all(format!("ok {bus}\n").as_bytes());
    }

    /// Start the graphical units, in the cgroup of the session whose display they use: a session
    /// manager knows a process's session by its cgroup, and polkit asks it. The bus goes there
    /// too, so that what it starts belongs to the session. Does not wait for the units.
    fn open(
        &self,
        cgroup: Option<String>,
        environment: &[u8],
        bus: Option<&Child>,
    ) -> Option<(Option<Child>, bool)> {
        let root = &self.user.root;
        if let Err(error) = write_private(&root.join("graphical.env"), environment) {
            warn!(
                "could not write the display's variables for {}: {error}",
                self.name
            );
            return None;
        }

        let own = session_path();
        let mut moved_bus = false;
        if let Some(cgroup) = cgroup {
            if own.as_ref() == Some(&cgroup) || crate::broker::available(self.name) {
                let _ = fs::write(root.join("session-cgroup"), format!("{cgroup}\n"));
                moved_bus = own.as_ref() != Some(&cgroup)
                    && bus.is_some_and(|bus| {
                        crate::broker::enter(self.name, bus.id(), &format!("{cgroup}/session"))
                    });
            }
        }

        let opening = self.user.graphical.as_ref().and_then(|graphical| {
            let (out, err) = output();
            command(&graphical.open)
                .stdout(out)
                .stderr(err)
                .spawn()
                .map_err(|error| warn!("could not start {}'s graphical units: {error}", self.name))
                .ok()
        });
        Some((opening, moved_bus))
    }

    /// Stop the graphical units, wait for that, and tell the session.
    fn close(&self, mut graphical: Graphical, bus: Option<&Child>) {
        if let Some(mut child) = graphical.opening.take() {
            if !matches!(child.try_wait(), Ok(Some(_))) {
                // TERM, so that it can leave the supervisor's state in order
                let _ = Command::new(&self.config.kill)
                    .arg("-TERM")
                    .arg(child.id().to_string())
                    .status();
                reap_within_grace(&mut child, "the start of the graphical units");
            }
        }

        if let Some(config) = &self.user.graphical {
            let (out, err) = output();
            match command(&config.close).stdout(out).stderr(err).spawn() {
                Ok(mut child) => reap_within_grace(&mut child, "the stop of the graphical units"),
                Err(error) => warn!("could not stop {}'s graphical units: {error}", self.name),
            }
        }

        // before the session kills what is left in its cgroup
        if let Some((bus, own)) = bus.filter(|_| graphical.moved_bus).zip(session_path()) {
            crate::broker::enter(self.name, bus.id(), &format!("{own}/session"));
        }

        let root = &self.user.root;
        let _ = fs::remove_file(root.join("session-cgroup"));
        let _ = fs::remove_file(root.join("graphical.env"));
        let _ = graphical.stream.shutdown(Shutdown::Both);
    }
}

impl Graphical {
    /// Report a failure to start the units, once. The session goes on without them.
    fn poll(&mut self, name: &str) {
        let Some(child) = self.opening.as_mut() else {
            return;
        };
        if let Ok(Some(status)) = child.try_wait() {
            self.opening = None;
            if !status.success() {
                let code = status_code(status);
                warn!("starting {name}'s graphical units exited {code}");
            }
        }
    }
}

fn runtime_dir() -> Option<PathBuf> {
    env::var_os("XDG_RUNTIME_DIR")
        .filter(|dir| !dir.is_empty())
        .map(PathBuf::from)
}

/// what tells a directory from another at the same path
fn identity(dir: &Path) -> Option<(u64, u64)> {
    let metadata = fs::metadata(dir).ok()?;
    Some((metadata.dev(), metadata.ino()))
}

/// Whether PAM has a session open for the user. Each is a file named after the process that
/// opened it, which closes it too, unless it was killed.
fn pam_session(name: &str) -> bool {
    let Ok(sessions) = fs::read_dir(Path::new(STATE).join(name).join("sessions")) else {
        return false;
    };
    sessions
        .flatten()
        .filter_map(|entry| entry.file_name().to_str()?.parse::<i32>().ok())
        .any(|pid| {
            // SAFETY: signal 0 sends nothing
            pid > 0
                && (unsafe { kill(pid, 0) } == 0
                    || io::Error::last_os_error().raw_os_error() != Some(ESRCH))
        })
}

/// Write a file only the user may read, as with a process's environment.
fn write_private(path: &Path, contents: &[u8]) -> io::Result<()> {
    // removed first, so that the mode is that of a new file
    let _ = fs::remove_file(path);
    File::options()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)?
        .write_all(contents)
}

/// The variables in `names` that are set, as text a shell can source.
fn shell_exports(names: &[String]) -> Vec<u8> {
    use std::os::unix::ffi::OsStrExt;

    let mut environment = Vec::new();
    for name in names.iter().filter(|name| crate::is_name(name)) {
        if let Some(value) = env::var_os(name) {
            environment.extend_from_slice(format!("export {name}=").as_bytes());
            environment.extend_from_slice(&quoted(value.as_bytes()));
            environment.push(b'\n');
        }
    }
    environment
}

/// The request to open the graphical units' lock, with the variables in `names` for them.
pub fn graphical_request(names: &[String]) -> Vec<u8> {
    let environment = shell_exports(names);
    let cgroup = session_path().unwrap_or_else(|| "-".into());
    let mut request = format!("graphical {cgroup} {}\n", environment.len()).into_bytes();
    request.extend_from_slice(&environment);
    request
}

/// The directory of the user's locks and socket, from the configuration at `dir`: for a caller
/// that needs nothing else of it.
pub fn root(dir: &Path, name: &str) -> Option<PathBuf> {
    read_field(&dir.join("users").join(name).join("root")).map(PathBuf::from)
}
