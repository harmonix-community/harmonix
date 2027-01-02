//! A session's cgroup, S: the login is in `S/session`, and `S/delegated` is the user's, where
//! their units make their own, in `login` and `graphical`.
//!
//! elogind lays its sessions out like that, sessiond only makes S, and without a session manager
//! harmonix makes it, as user/session-<pid>. A user's service manager gets one of its own, as
//! user/manager-<name>.
//!
//! Paths of cgroups are relative to `ROOT`.

use crate::{read_field, Account, POLL};
use std::fs;
use std::os::unix::fs::chown;
use std::path::{Path, PathBuf};
use std::thread::sleep;

pub const ROOT: &str = "/sys/fs/cgroup";

/// what a user must own of a cgroup to manage what is below it
const DELEGATED: [&str; 4] = [
    ".",
    "cgroup.procs",
    "cgroup.subtree_control",
    "cgroup.threads",
];

/// what the session manager does with a session's cgroup
#[derive(Clone, Copy, PartialEq)]
pub enum By {
    /// nothing: harmonix makes it, and removes it
    None,
    /// makes it
    Made,
    /// makes it and lays it out
    LaidOut,
    /// makes it, and systemd is pid 1: nothing lays it out, and harmonix places nothing
    Found,
}

pub struct Sessions {
    pub by: By,
    /// top-level cgroups that hold units, not sessions
    unit_groups: Vec<String>,
    /// files of the `user` group, for sessions that are not in it
    settings: Vec<(String, String)>,
}

impl Sessions {
    pub fn load(dir: &Path) -> Option<Sessions> {
        let by = match read_field(&dir.join("cgroups"))?.as_str() {
            "made" => By::Made,
            "laid-out" => By::LaidOut,
            "found" => By::Found,
            _ => By::None,
        };
        let lines = |name: &str| read_field(&dir.join(name)).unwrap_or_default();
        Path::new(ROOT)
            .join("cgroup.controllers")
            .exists()
            .then(|| Sessions {
                by,
                unit_groups: lines("unit-groups").lines().map(String::from).collect(),
                settings: lines("cgroup-settings")
                    .lines()
                    .filter_map(|line| line.split_once('='))
                    .map(|(file, value)| (file.into(), value.into()))
                    .collect(),
            })
    }

    /// Put the login process `pid` in a cgroup laid out as a session's, and return that.
    pub fn open(&self, by: By, pid: u32, account: &Account) -> Option<String> {
        if by == By::None && self.by != By::Found {
            let session = format!("/user/session-{pid}");
            lay_out(&session, pid, account);
            return Some(session);
        }

        let session = login(pid)?;
        let top = session.trim_start_matches('/').split('/').next()?;
        // no session manager placed it
        if top.is_empty()
            || self
                .unit_groups
                .iter()
                .any(|group| top.strip_suffix(".slice").unwrap_or(top) == group)
        {
            return None;
        }
        if by == By::Made {
            lay_out(&session, pid, account);
        } else {
            for (file, value) in &self.settings {
                let file = path(&session).join(file);
                if let Err(error) = fs::write(&file, value) {
                    warning!("{}: {error}", file.display());
                }
            }
        }
        Some(session)
    }
}

pub fn path(cgroup: &str) -> PathBuf {
    Path::new(ROOT).join(cgroup.trim_start_matches('/'))
}

/// the cgroup a process is in
pub fn of(pid: u32) -> Option<String> {
    let cgroups = fs::read_to_string(format!("/proc/{pid}/cgroup")).ok()?;
    Some(
        cgroups
            .lines()
            .find_map(|line| line.strip_prefix("0::"))?
            .to_string(),
    )
}

/// the session of a login process, laid out or not
pub fn login(pid: u32) -> Option<String> {
    let own = of(pid)?;
    Some(own.strip_suffix("/session").unwrap_or(&own).to_string())
}

/// the session this process is in, or None outside one that is laid out
pub fn session() -> Option<String> {
    let own = of(std::process::id())?;
    let session = own.strip_suffix("/session")?;
    (!session.is_empty()).then(|| session.to_string())
}

pub fn enter(cgroup: &str, pid: u32) -> bool {
    fs::write(path(cgroup).join("cgroup.procs"), pid.to_string()).is_ok()
}

/// Lay `session` out for the user, with `pid` in it. Made if it does not exist.
pub fn lay_out(session: &str, pid: u32, account: &Account) {
    let dir = path(session);
    for part in ["session", "delegated"] {
        let _ = fs::create_dir_all(dir.join(part));
    }
    if !enter(&format!("{session}/session"), pid) {
        warning!("cannot enter {session}/session");
    }
    // the session holds no process now, so it may enable controllers for its children
    let controllers = read_field(&dir.join("cgroup.controllers")).unwrap_or_default();
    for controller in controllers.split_whitespace() {
        for dir in [dir.clone(), dir.join("delegated")] {
            let _ = fs::write(dir.join("cgroup.subtree_control"), format!("+{controller}"));
        }
    }
    for dir in [dir.clone(), dir.join("session"), dir.join("delegated")] {
        for file in DELEGATED {
            let _ = chown(dir.join(file), Some(account.uid), None);
        }
    }
}

/// every pid in the cgroup at `dir` and below it
pub fn pids_below(dir: &Path) -> Vec<u32> {
    let mut pids: Vec<u32> = read_field(&dir.join("cgroup.procs"))
        .unwrap_or_default()
        .lines()
        .filter_map(|pid| pid.parse().ok())
        .collect();
    for child in children(dir) {
        pids.extend(pids_below(&child));
    }
    pids
}

fn children(dir: &Path) -> Vec<PathBuf> {
    fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .filter(|entry| entry.file_type().is_ok_and(|kind| kind.is_dir()))
        .map(|entry| entry.path())
        .collect()
}

pub fn kill(cgroup: &str) {
    let _ = fs::write(path(cgroup).join("cgroup.kill"), "1");
}

/// Remove a cgroup and those below it once they are empty, for up to ten seconds: what was in
/// them may take a moment to exit.
pub fn remove(cgroup: &str) {
    let dir = path(cgroup);
    for _ in 0..100 {
        let events = read_field(&dir.join("cgroup.events")).unwrap_or_default();
        if !events.lines().any(|line| line == "populated 1") {
            break;
        }
        sleep(POLL);
    }
    remove_below(&dir);
}

fn remove_below(dir: &Path) {
    for child in children(dir) {
        remove_below(&child);
    }
    let _ = fs::remove_dir(dir);
}
