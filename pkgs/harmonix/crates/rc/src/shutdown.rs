//! The way down: what a thin init runs on a shutdown signal, with reboot or poweroff as its
//! argument.

use crate::latch::Latches;
use crate::manifest::Manifest;
use crate::proc;
use std::path::Path;
use std::process::{Command, ExitCode};
use std::time::{Duration, Instant};

/// What the machine was asked to do, parsed once from the argument.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Action {
    Reboot,
    /// halt is poweroff on the thin backends
    Poweroff,
}

impl Action {
    pub fn parse(s: &str) -> Option<Self> {
        match s {
            "reboot" => Some(Action::Reboot),
            "poweroff" | "halt" => Some(Action::Poweroff),
            _ => None,
        }
    }
}

/// Stopping is TERM, then KILL after a fixed grace period.
const GRACE: Duration = Duration::from_secs(5);
const POLL: Duration = Duration::from_millis(100);

/// `stop`, then `reboot`.
pub fn run(manifest: &Manifest, action: Action) -> ExitCode {
    stop(manifest);
    reboot(action)
}

/// Stop every unit, then run the shutdown units. Returns, leaving the machine up: this is what
/// a PID 1 hosting harmonix-rc runs before it reboots.
pub fn stop(manifest: &Manifest) -> ExitCode {
    let latches = Latches::new(&manifest.latch_dir);

    terminate(&latches);
    await_quiet(&latches);
    kill(&latches);

    // before the shutdown units, so swapoff has no live session's pages to read back in
    sweep(&manifest.sweep_cgroups);

    run_shutdown_side(manifest);

    ExitCode::SUCCESS
}

/// Sync, then reboot(2). Does not return.
///
/// `sync` only, no unmount: unmounting hung on swap-backed filesystems and failed with no
/// console left to report it. Unclean filesystems are only cosmetic (vfat's dirty bit).
pub fn reboot(action: Action) -> ExitCode {
    unsafe {
        libc::sync();
    }

    enter(action)
}

/// Write the stop file before signalling, so the supervise loop exits (removing the pidfile)
/// rather than restarting.
fn terminate(latches: &Latches) {
    for unit in latches.with_suffix(".pid") {
        let _ = std::fs::write(latches.stop(&unit), "");
        if let Some(pid) = latches.read_pid(&unit) {
            proc::kill_group(pid, libc::SIGTERM);
        }
    }
}

/// Wait until the units' pidfiles are gone, up to the grace period.
/// Usually about 0.1s.
fn await_quiet(latches: &Latches) {
    let deadline = std::time::Instant::now() + GRACE;

    while std::time::Instant::now() < deadline {
        let pending = !latches.with_suffix(".pid").is_empty();
        if !pending {
            return;
        }
        proc::sleep(POLL);
    }
}

fn kill(latches: &Latches) {
    for unit in latches.with_suffix(".pid") {
        if let Some(pid) = latches.read_pid(&unit) {
            proc::kill_group(pid, libc::SIGKILL);
        }
    }
}

/// Empty the manifest's `sweep_cgroups`: TERM to every process in each subtree, the same grace
/// as the units, then `cgroup.kill`, and a wait for the killed to be gone. A cgroup that does
/// not exist is already empty.
fn sweep(cgroups: &[String]) {
    if cgroups.is_empty() {
        return;
    }

    for cg in cgroups {
        signal_tree(Path::new(cg), libc::SIGTERM);
    }
    await_empty(cgroups);

    for cg in cgroups {
        // cgroup.kill is Linux 5.14; before it, KILL each process, which can miss a fork
        if std::fs::write(Path::new(cg).join("cgroup.kill"), "1").is_err() {
            signal_tree(Path::new(cg), libc::SIGKILL);
        }
    }
    await_empty(cgroups);
}

/// Signal every process in `cg` and its descendants.
fn signal_tree(cg: &Path, signal: i32) {
    if let Ok(procs) = std::fs::read_to_string(cg.join("cgroup.procs")) {
        for pid in procs.lines().filter_map(|l| l.trim().parse::<i32>().ok()) {
            unsafe {
                libc::kill(pid, signal);
            }
        }
    }

    let Ok(entries) = std::fs::read_dir(cg) else {
        return;
    };
    for entry in entries.flatten() {
        if entry.file_type().is_ok_and(|t| t.is_dir()) {
            signal_tree(&entry.path(), signal);
        }
    }
}

/// Wait until no cgroup has a process left in its subtree, up to the grace period.
fn await_empty(cgroups: &[String]) {
    let deadline = Instant::now() + GRACE;

    while Instant::now() < deadline && cgroups.iter().any(|cg| populated(Path::new(cg))) {
        proc::sleep(POLL);
    }
}

/// `populated 1` in cgroup.events, which counts the whole subtree.
fn populated(cg: &Path) -> bool {
    std::fs::read_to_string(cg.join("cgroup.events"))
        .is_ok_and(|events| events.lines().any(|l| l == "populated 1"))
}

/// The shutdown units, already one script in dependency order (providers/services/shutdown.nix).
fn run_shutdown_side(manifest: &Manifest) {
    let Some(command) = &manifest.shutdown_command else {
        return;
    };

    let _ = Command::new(&manifest.shell).arg("-c").arg(command).status();
}

/// reboot(2) directly. Does not return; if it does, the call failed.
fn enter(action: Action) -> ExitCode {
    let cmd = match action {
        Action::Reboot => libc::RB_AUTOBOOT,
        Action::Poweroff => libc::RB_POWER_OFF,
    };

    unsafe {
        libc::reboot(cmd);
    }

    eprintln!(
        "harmonix-rc shutdown: reboot(2) for {action:?} returned, which means it failed: {}",
        std::io::Error::last_os_error()
    );
    ExitCode::from(1)
}
