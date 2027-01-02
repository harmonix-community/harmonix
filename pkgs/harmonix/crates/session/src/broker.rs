//! Moves a user's processes between the cgroups of that user's sessions.
//!
//! The kernel lets a user move a process only below a cgroup they own, and nothing of theirs is
//! above two sessions. The manager has a cgroup of its own, beside the sessions, while the
//! graphical units belong in the session with the display.
//!
//! Runs as root, in the process that started the manager; see login.rs. It moves only processes
//! that run as the user, only from and to a cgroup laid out as a session (`<session>/session` and
//! `<session>/delegated`) whose `delegated` the user owns.

use crate::STATE;
use std::fs;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::os::unix::fs::{chown, MetadataExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::time::Duration;

const CGROUPS: &str = "/sys/fs/cgroup";
const ANSWER: Duration = Duration::from_secs(1);

fn socket(name: &str) -> PathBuf {
    Path::new(STATE).join(name).join("broker")
}

/// whether the user has a broker
pub fn available(name: &str) -> bool {
    UnixStream::connect(socket(name)).is_ok()
}

/// Ask the user's broker to move `pid` to `cgroup`, relative to /sys/fs/cgroup.
pub fn enter(name: &str, pid: u32, cgroup: &str) -> bool {
    let ask = || -> io::Result<String> {
        let mut stream = UnixStream::connect(socket(name))?;
        stream.set_read_timeout(Some(ANSWER))?;
        stream.write_all(format!("{pid} {cgroup}\n").as_bytes())?;
        let mut answer = String::new();
        BufReader::new(&stream).read_line(&mut answer)?;
        Ok(answer)
    };
    ask().is_ok_and(|answer| answer == "ok\n")
}

/// The session a cgroup is part of, or None when it is not laid out as one.
fn session_of(cgroup: &str) -> Option<&str> {
    let plain = cgroup
        .strip_prefix('/')?
        .split('/')
        .all(|part| !matches!(part, "" | "." | ".."));
    if !plain {
        return None;
    }
    let session = match cgroup.split_once("/delegated/") {
        Some((session, _)) => session,
        None => cgroup.strip_suffix("/session")?,
    };
    (!session.is_empty()).then_some(session)
}

/// whether `cgroup` is in a session of the user's
fn is_theirs(cgroup: &str, uid: u32) -> bool {
    session_of(cgroup).is_some_and(|session| {
        fs::symlink_metadata(format!("{CGROUPS}{session}/delegated"))
            .is_ok_and(|delegated| delegated.is_dir() && delegated.uid() == uid)
    })
}

/// whether every uid of the process is the user's, so not one of a setuid program's
fn runs_as(pid: u32, uid: u32) -> bool {
    let Ok(status) = fs::read_to_string(format!("/proc/{pid}/status")) else {
        return false;
    };
    let uid = uid.to_string();
    status
        .lines()
        .find_map(|line| line.strip_prefix("Uid:"))
        .is_some_and(|uids| uids.split_whitespace().all(|each| each == uid))
}

fn serve(stream: &UnixStream, uid: u32) -> Option<()> {
    stream.set_read_timeout(Some(ANSWER)).ok()?;
    let mut line = String::new();
    BufReader::new(stream.take(4096))
        .read_line(&mut line)
        .ok()?;
    let (pid, cgroup) = line.strip_suffix('\n')?.split_once(' ')?;
    let pid: u32 = pid.parse().ok().filter(|pid| *pid > 1)?;

    let now = fs::read_to_string(format!("/proc/{pid}/cgroup")).ok()?;
    let now = now.lines().find_map(|line| line.strip_prefix("0::"))?;
    if !(runs_as(pid, uid) && is_theirs(now, uid) && is_theirs(cgroup, uid)) {
        return None;
    }
    fs::write(format!("{CGROUPS}{cgroup}/cgroup.procs"), pid.to_string()).ok()
}

/// Serve the user `name`, whose uid is `uid`, until killed.
pub fn run(name: &str, uid: u32) -> i32 {
    let path = socket(name);
    let _ = fs::remove_file(&path);
    let listener = UnixListener::bind(&path).and_then(|listener| {
        // connecting takes write access, which only the user gets
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600))?;
        chown(&path, Some(uid), None)?;
        Ok(listener)
    });
    let listener = match listener {
        Ok(listener) => listener,
        Err(error) => {
            warning!("{}: {error}", path.display());
            return 1;
        }
    };

    for stream in listener.incoming() {
        match stream {
            Ok(mut stream) => {
                let answer: &[u8] = match serve(&stream, uid) {
                    Some(()) => b"ok\n",
                    None => b"no\n",
                };
                let _ = stream.write_all(answer);
            }
            Err(_) => std::thread::sleep(Duration::from_millis(100)),
        }
    }
    0
}

#[cfg(test)]
mod tests {
    use super::session_of;

    #[test]
    fn only_sessions() {
        assert_eq!(session_of("/c1/session"), Some("/c1"));
        assert_eq!(
            session_of("/user/manager-a/delegated/login/x"),
            Some("/user/manager-a")
        );
        // the first, so that a user's own `delegated` below it counts for nothing
        assert_eq!(session_of("/c1/delegated/a/delegated/b"), Some("/c1"));

        for other in [
            "/session",
            "/delegated/x",
            "/c1",
            "/c1/delegated",
            "c1/session",
            "/c1/delegated/../../system/session",
            "/c1//session",
            "",
        ] {
            assert_eq!(session_of(other), None, "{other}");
        }
    }
}
