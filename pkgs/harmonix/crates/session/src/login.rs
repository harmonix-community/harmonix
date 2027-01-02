//! A login session's start and end, and the user's service manager between them. As root.
//!
//! `STATE/<user>` has:
//!
//!   sessions/<pid>  a session, by the process that opened it and closes it: when that process
//!                   started, the cgroup it came from, and the session's
//!   env             the environment for the user's manager, from their last login
//!   variables       what PAM's pam_env sets in the login
//!   graphical/      the user's: a file per session that had a compositor; see `note_graphical`
//!   lock            held while a manager runs
//!   broker          see broker.rs

use crate::{
    broker, cgroup, expand, log_to, manager, read_field, send, write_private, Account, Config,
    PENDING, SIGKILL, SIGTERM, STATE, WAKE,
};
use std::collections::BTreeMap;
use std::env;
use std::ffi::{OsStr, OsString};
use std::fs::{self, File};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::os::fd::IntoRawFd;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::{chown, PermissionsExt};
use std::os::unix::net::UnixStream;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::Ordering;
use std::thread::{self, sleep};
use std::time::{Duration, Instant};

/// How long a login waits for the manager. One that is stopping has to finish before the next
/// starts.
const PATIENCE: Duration = Duration::from_secs(15);

/// what is only true of one session, and so not for the manager
const OF_ONE_SESSION: [&str; 21] = [
    "DISPLAY",
    "WAYLAND_DISPLAY",
    "XAUTHORITY",
    "DBUS_SESSION_BUS_ADDRESS",
    "XDG_CURRENT_DESKTOP",
    "XDG_SEAT",
    "XDG_VTNR",
    "XDG_SESSION_ID",
    "XDG_SESSION_TYPE",
    "XDG_SESSION_CLASS",
    "XDG_SESSION_DESKTOP",
    "SSH_CONNECTION",
    "SSH_CLIENT",
    "SSH_TTY",
    "SSH_AUTH_INFO_0",
    "PAM_USER",
    "PAM_RUSER",
    "PAM_RHOST",
    "PAM_SERVICE",
    "PAM_TTY",
    "PAM_TYPE",
];

extern "C" {
    fn setsid() -> i32;
}

fn state(user: &str) -> PathBuf {
    Path::new(STATE).join(user)
}

fn marker(user: &str, pid: u32) -> PathBuf {
    state(user).join("sessions").join(pid.to_string())
}

/// When a process started, which tells it from a later one with its pid.
fn started(pid: u32) -> Option<String> {
    let stat = fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    // the name, in parentheses, may hold anything
    let (_, fields) = stat.rsplit_once(')')?;
    fields.split_whitespace().nth(19).map(String::from)
}

/// Whether the user has a session. One whose process was killed before it closed it is over.
pub fn has_session(user: &str) -> bool {
    fs::read_dir(state(user).join("sessions"))
        .into_iter()
        .flatten()
        .flatten()
        .any(|entry| {
            let pid = entry.file_name().to_str().and_then(|pid| pid.parse().ok());
            let since = read_field(&entry.path());
            pid.and_then(started)
                .is_some_and(|now| since.is_some_and(|since| since.lines().next() == Some(&now)))
        })
}

/// Make a directory that others may look into, whatever the caller's umask.
fn make_dir(path: &Path) {
    let _ = fs::create_dir_all(path);
    let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o755));
}

/// The file that says a session, by its cgroup, had a compositor.
fn graphical(user: &str, session: &str) -> PathBuf {
    state(user)
        .join("graphical")
        .join(session.replace('/', "!"))
}

/// Have what is left of this process's session killed when PAM closes it. Called as the user.
pub fn note_graphical(user: &str) {
    if let Some(session) = cgroup::login(std::process::id()) {
        // not there for a login that did not go through PAM
        let _ = File::create(graphical(user, &session));
    }
}

/// Open the session of the login process `pid`. Returns the variables it gets, or nothing for a
/// user without services.
fn open(
    config: &Config,
    account: &Account,
    pid: u32,
    by: Option<cgroup::By>,
) -> BTreeMap<String, String> {
    let dir = state(&account.name);
    for dir in [Path::new(STATE), &dir, &dir.join("sessions")] {
        make_dir(dir);
    }

    // for `sessionVariables`, which PAM may not have these for yet
    env::set_var("HOME", &account.home);
    env::set_var("USER", &account.name);
    env::set_var("LOGNAME", &account.name);
    env::set_var("SHELL", &account.shell);

    let was = cgroup::of(pid).unwrap_or_default();
    let session = config
        .cgroups
        .as_ref()
        .and_then(|sessions| sessions.open(by.unwrap_or(sessions.by), pid, account))
        .unwrap_or_default();
    let theirs = dir.join("graphical");
    make_dir(&theirs);
    let _ = chown(&theirs, Some(account.uid), None);
    // of an earlier session with the same cgroup, that was not closed
    let _ = fs::remove_file(graphical(&account.name, &session));

    let note = format!("{}\n{was}\n{session}\n", started(pid).unwrap_or_default());
    if let Err(error) = fs::write(marker(&account.name, pid), note) {
        warning!("could not note the session of {}: {error}", account.name);
    }

    let mut variables = BTreeMap::new();
    let Some(user) = config.users.get(&account.name) else {
        return variables;
    };

    // made at boot too, which an early login does not wait for
    if let Some(parent) = user.root.parent() {
        make_dir(parent);
    }
    make_dir(&user.root);
    let _ = chown(&user.root, Some(account.uid), None);

    for (name, value) in &user.variables {
        let value = expand(value);
        env::set_var(name, &value);
        variables.insert(name.clone(), value);
    }

    let mut environment = Vec::new();
    for (name, value) in env::vars_os() {
        if !OF_ONE_SESSION.iter().any(|one| name == *one) {
            environment.extend_from_slice(name.as_bytes());
            environment.push(b'=');
            environment.extend_from_slice(value.as_bytes());
            environment.push(0);
        }
    }
    if let Err(error) = write_private(&dir.join("env"), &environment) {
        warning!(
            "could not write the environment of {}: {error}",
            account.name
        );
    }

    match start(config, account, &user.root) {
        Some(bus) if !bus.is_empty() => {
            variables.insert("DBUS_SESSION_BUS_ADDRESS".into(), bus);
        }
        Some(_) => {}
        None => warning!("the service manager for {} did not come up", account.name),
    }
    variables
}

/// Have the user's manager up, and return its bus's address.
fn start(config: &Config, account: &Account, root: &Path) -> Option<String> {
    let begun = Instant::now();
    loop {
        if let Some(bus) = manager::attach(root) {
            return Some(bus);
        }
        if begun.elapsed() >= PATIENCE {
            return None;
        }

        let mut command = match &config.start {
            Some(argv) => {
                let argv: Vec<String> = argv
                    .iter()
                    .map(|arg| arg.replace("%u", &account.name))
                    .collect();
                let mut command = crate::command(&argv);
                // the user's, where root must not leave anything: on a terminal, systemctl would
                // make $XDG_RUNTIME_DIR/systemd, which the user's systemd then cannot write to
                command.env_remove("XDG_RUNTIME_DIR");
                command
            }
            None => {
                let mut command = Command::new(env::current_exe().ok()?);
                command.args(["manager", &account.name]);
                // SAFETY: setsid is async-signal-safe
                unsafe {
                    command.pre_exec(|| {
                        setsid();
                        Ok(())
                    });
                }
                command
            }
        };
        let (out, err) = crate::output();
        // not waited for: this process ends before it does, and it gives way to one that runs
        let started = command.stdin(Stdio::null()).stdout(out).stderr(err).spawn();
        if let Err(error) = started {
            warning!("could not start a service manager: {error}");
            return None;
        }
        sleep(Duration::from_millis(200));
    }
}

/// Close the session of the login process `pid`.
fn close(config: &Config, account: &Account, pid: u32) {
    let marker = marker(&account.name, pid);
    let note = read_field(&marker).unwrap_or_default();
    let _ = fs::remove_file(&marker);

    let mut note = note.lines().skip(1);
    let was = note.next().unwrap_or("");
    let session = note.next().unwrap_or("");
    if !session.is_empty() {
        let left = fs::remove_file(graphical(&account.name, session)).is_ok();
        close_cgroup(session, was, pid, left);
    }

    if let Some(user) = config.users.get(&account.name) {
        // the manager then sees the session is gone
        manager::wake(&user.root);
    }
}

/// With `graphical`, kill what the session left: a compositor's programs are of no use without it.
/// What another login leaves, such as tmux, stays. Then remove a cgroup harmonix made.
fn close_cgroup(session: &str, was: &str, pid: u32, graphical: bool) {
    let me = std::process::id();
    let own = session == format!("/user/session-{pid}");
    if own {
        // The login process is still in it, closing the session, and so is this one. Back where
        // it was, or to the root, which takes any process.
        cgroup::enter("/", me);
        if was.is_empty() || !cgroup::enter(was, pid) {
            cgroup::enter("/", pid);
        }
    }

    if graphical {
        for left in cgroup::pids_below(&cgroup::path(session)) {
            if left != me && left != pid {
                send(left, SIGKILL);
            }
        }
    }

    if own {
        // in the background, as what is left may take its time
        if let Ok(exe) = env::current_exe() {
            let _ = Command::new(exe)
                .args(["remove-cgroup", session])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .process_group(0)
                .spawn();
        }
    }
}

/// What pam_env reads: NAME="value". It keeps the quotes inside, and drops the last one. There is
/// no writing a `#`, which starts a comment wherever it is; the module warns of those.
fn pam_variables(variables: &BTreeMap<String, String>, service: &str) -> String {
    variables
        .iter()
        // sshd puts PAM's variables over its own, and this would hide a forwarded agent
        .filter(|(name, _)| !(service == "sshd" && *name == "SSH_AUTH_SOCK"))
        .filter(|(_, value)| !value.contains(['#', '\n']))
        .map(|(name, value)| format!("{name}=\"{value}\"\n"))
        .collect()
}

/// What pam_exec runs. Its parent is the process that opens the session, and closes it.
pub fn pam(config: &Config) -> i32 {
    // pam_exec drops the output. Where a unit without a logger writes, as the system's do.
    if let Ok(console) = File::options().append(true).open("/dev/console") {
        log_to(console);
    }

    let name = env::var("PAM_USER").unwrap_or_default();
    let Some(account) = Account::named(&name) else {
        return 0;
    };
    let pid = std::os::unix::process::parent_id();

    match env::var("PAM_TYPE").as_deref() {
        Ok("open_session") => {
            let variables = open(config, &account, pid, None);
            if config.users.contains_key(&name) {
                let service = env::var("PAM_SERVICE").unwrap_or_default();
                let file = state(&name).join("variables");
                let text = pam_variables(&variables, &service);
                if let Err(error) = write_private(&file, text.as_bytes()) {
                    warning!("{}: {error}", file.display());
                }
            }
        }
        Ok("close_session") => close(config, &account, pid),
        _ => {}
    }
    0
}

/// Run a command as the user, in a session of its own, for a login that does not go through PAM.
pub fn run(config: &Config, name: &str, argv: &[OsString]) -> i32 {
    let Some(account) = Account::named(name) else {
        warning!("there is no user {name}");
        return 1;
    };
    let me = std::process::id();
    let variables = open(config, &account, me, Some(cgroup::By::None));

    let child = account
        .command(config, &argv[0])
        .args(&argv[1..])
        .envs(&variables)
        .spawn();
    let status = match child {
        Ok(mut child) => wait(&mut child),
        Err(error) => {
            warning!("could not run {}: {error}", argv[0].to_string_lossy());
            1
        }
    };

    close(config, &account, me);
    status
}

/// Wait for a child, passing on what this process is told to stop with.
fn wait(child: &mut Child) -> i32 {
    let pid = child.id();
    if let Ok((mut reader, writer)) = UnixStream::pair() {
        WAKE.store(writer.into_raw_fd(), Ordering::SeqCst);
        thread::spawn(move || {
            while reader.read_exact(&mut [0]).is_ok() {
                if PENDING.swap(0, Ordering::SeqCst) != 0 {
                    send(pid, SIGTERM);
                }
            }
        });
    }
    child.wait().map_or(1, crate::status_code)
}

/// Run the user's manager and what it needs root for, until it ends. Outside any session.
pub fn manage(config: &Config, name: &str) -> i32 {
    let (Some(account), true) = (Account::named(name), config.users.contains_key(name)) else {
        warning!("{name} has no services");
        return 1;
    };
    let dir = state(name);

    // one at a time, to the end of the cleanup below
    let _lock = match File::create(dir.join("lock")) {
        Ok(file) if file.try_lock().is_ok() => file,
        _ => return 0,
    };

    let environment: Vec<(OsString, OsString)> = fs::read(dir.join("env"))
        .unwrap_or_default()
        .split(|byte| *byte == 0)
        .filter_map(|entry| {
            let at = entry.iter().position(|byte| *byte == b'=')?;
            let part = |bytes: &[u8]| OsString::from_vec(bytes.to_vec());
            Some((part(&entry[..at]), part(&entry[at + 1..])))
        })
        .collect();

    // it belongs to no session, so it has a cgroup of its own
    let own = format!("/user/manager-{name}");
    let placed = config
        .cgroups
        .as_ref()
        .is_some_and(|sessions| sessions.by != cgroup::By::Found);
    if placed {
        cgroup::lay_out(&own, std::process::id(), &account);
        let (name, uid) = (account.name.clone(), account.uid);
        thread::spawn(move || broker::run(&name, uid));
    }
    let held = hold_runtime_dir(account.uid, 1);

    let exe = env::current_exe().unwrap_or_default();
    let child = account
        .command(config, exe.as_os_str())
        .arg("serve")
        .env_clear()
        .envs(environment)
        .env("HOME", &account.home)
        .env("USER", &account.name)
        .env("LOGNAME", &account.name)
        .env("SHELL", &account.shell)
        .spawn();
    let status = match child {
        Ok(mut child) => wait(&mut child),
        Err(error) => {
            warning!("could not run {}: {error}", exe.display());
            1
        }
    };

    let _ = fs::remove_file(dir.join("broker"));
    if placed {
        cgroup::enter("/", std::process::id());
        cgroup::kill(&own);
        cgroup::remove(&own);
    }
    if held {
        hold_runtime_dir(account.uid, -1);
    }
    status
}

/// Count the manager as a session for pam_rundir, which would remove the runtime directory with
/// the last one: +1, and -1 to end that. Returns whether it is counted. It is not when the
/// directory is another session manager's: pam_rundir counts in a file, which then is not there or
/// has no session in it.
fn hold_runtime_dir(uid: u32, by: i64) -> bool {
    let count = || -> io::Result<bool> {
        let mut file = File::options()
            .read(true)
            .write(true)
            .open(format!("/run/user/.{uid}"))?;
        file.lock()?;
        let mut text = String::new();
        file.read_to_string(&mut text)?;
        // not a number when pam_rundir has given up on the directory
        let Some(count) = text.parse::<i64>().ok().filter(|count| *count > 0) else {
            return Ok(false);
        };
        let count = count + by;
        file.set_len(0)?;
        file.seek(SeekFrom::Start(0))?;
        file.write_all(count.to_string().as_bytes())?;
        if count == 0 {
            fs::remove_dir_all(format!("/run/user/{uid}"))?;
        }
        Ok(true)
    };
    count().unwrap_or_else(|error| {
        if error.kind() != io::ErrorKind::NotFound {
            warning!("/run/user/.{uid}: {error}");
        }
        false
    })
}

/// The manager itself, as the user.
pub fn serve(config: &Config) -> i32 {
    match Account::current() {
        Some(account) => manager::run(config, &account.name),
        None => 1,
    }
}

/// Move a process of this user's to another of their cgroups, through the broker.
pub fn enter(pid: &OsStr, cgroup: &OsStr) -> i32 {
    let moved = || {
        let pid = pid.to_str()?.parse().ok()?;
        Some(broker::enter(
            &Account::current()?.name,
            pid,
            cgroup.to_str()?,
        ))
    };
    i32::from(moved() != Some(true))
}

#[cfg(test)]
mod tests {
    use super::pam_variables;
    use std::collections::BTreeMap;

    #[test]
    fn what_pam_env_gets() {
        let variables: BTreeMap<String, String> = [
            ("A", "it's \"1\""),
            ("COLOR", "#fff"),
            ("SSH_AUTH_SOCK", "/a"),
        ]
        .map(|(name, value)| (name.into(), value.into()))
        .into();
        assert_eq!(
            pam_variables(&variables, "login"),
            "A=\"it's \"1\"\"\nSSH_AUTH_SOCK=\"/a\"\n"
        );
        assert_eq!(pam_variables(&variables, "sshd"), "A=\"it's \"1\"\"\n");
    }
}
