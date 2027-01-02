//! A user's login session, and their services for as long as they have one.
//!
//!   harmonix-session pam                    from pam_exec, as a session opens and closes
//!   harmonix-session run <user> <command>   the same around a command, without PAM
//!
//! and, run by itself:
//!
//!   harmonix-session manager <user>         the user's service manager and what it needs root for
//!   harmonix-session serve                  the service manager, as the user
//!   harmonix-session enter <pid> <cgroup>   moves one of the user's units to their other session
//!   harmonix-session remove-cgroup <path>   removes a session's cgroup once it is empty

use harmonix_session::{cgroup, login, start, usage, warning, Config, CONFIG_DIR};
use std::env;
use std::ffi::OsString;
use std::path::Path;

fn main() {
    start("harmonix-session");

    let args: Vec<OsString> = env::args_os().skip(1).collect();
    let verb = args.first().and_then(|verb| verb.to_str()).unwrap_or("");
    let rest = args.get(1..).unwrap_or_default();

    // without the configuration, which a unit should not wait for
    match (verb, rest) {
        ("enter", [pid, cgroup]) => std::process::exit(login::enter(pid, cgroup)),
        ("remove-cgroup", [path]) => {
            cgroup::remove(&path.to_string_lossy());
            return;
        }
        _ => {}
    }

    let config = match Config::load(Path::new(CONFIG_DIR)) {
        Ok(config) => config,
        Err(error) => {
            warning!("could not read {CONFIG_DIR}: {error}");
            std::process::exit(1);
        }
    };
    std::process::exit(match (verb, rest) {
        ("pam", []) => login::pam(&config),
        ("run", [user, command @ ..]) if !command.is_empty() => {
            login::run(&config, &user.to_string_lossy(), command)
        }
        ("manager", [user]) => login::manage(&config, &user.to_string_lossy()),
        ("serve", []) => login::serve(&config),
        _ => usage("usage: harmonix-session pam | run <user> <command>..."),
    });
}
