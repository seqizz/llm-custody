//! `info`: where everything of this installation lives on the host.
//!
//! Read-only and offline: paths, symlink targets and directory listings,
//! nothing that runs nix or a session launcher. That keeps it usable as the
//! first thing to paste into a bug report, including from a host where the
//! thing being reported is that nix or a session hangs.

use std::env;
use std::fs;
use std::path::{Path, PathBuf};

use crate::launch;
use crate::paths::{self, Layout};
use crate::session::Registry;
use crate::util::{self, Result};

/// Environment variables read somewhere in the runner or in this binary.
/// Listed by name so the report shows only these and never the rest of the
/// operator's environment.
const ENV_VARS: &[&str] = &[
    "LLMCUSTODY_STATE_DIR",
    "LLMCUSTODY_PROFILE",
    "LLMCUSTODY_TMPDIR",
    "LLMCUSTODY_TOOLBOX_DIR",
    "LLMCUSTODY_TOOLBOX_FLAKE",
    "LLMCUSTODY_TOOLBOX_LEASE_DAYS",
    "LLMCUSTODY_TOOLBOX_AUTOPRUNE",
    "LLMCUSTODY_NOTIFY_HOOK",
    "LLMCUSTODY_USERVAR",
    "LLMCUSTODY_MCPCTL",
    launch::RUNNER_DIR_ENV,
    "XDG_CONFIG_HOME",
    "XDG_RUNTIME_DIR",
    "TMPDIR",
];

pub fn usage() {
    print!(
        "\
Usage: llm-custody [--dir PATH] info

Where this installation keeps its things: the binary and the runners it
launches, the state root with every tool's profiles and the persistent
domains file, the toolbox profile, the runtime registry with the run
directory and broker of each live session, and the environment variables
that move any of those.

Reads paths only, so it works while nix or a session is stuck. The state
root shown is the one a runner uses without --state-dir; a session started
with that flag keeps its state elsewhere, and its toolbox is the one --dir
has to name.
"
    );
}

fn section(title: &str, value: &str) {
    println!("{title:<9}{value}");
}

fn row(key: &str, value: &str) {
    println!("    {key:<9}{value}");
}

/// A path with what is wrong with it, when something is.
fn shown(p: &Path) -> String {
    if p.symlink_metadata().is_err() {
        format!("{} (absent)", p.display())
    } else {
        p.display().to_string()
    }
}

/// A symlink with the target it resolves to. A link whose target is gone is
/// reported as such: for `current` that is the difference between "nothing
/// installed" and "a garbage collection took the toolbox".
fn link(p: &Path) -> String {
    if p.symlink_metadata().is_err() {
        return format!("{} (absent)", p.display());
    }
    match fs::canonicalize(p) {
        Ok(real) if real != p => format!("{} -> {}", p.display(), real.display()),
        Ok(_) => p.display().to_string(),
        Err(_) => format!("{} (dangling)", p.display()),
    }
}

/// Sorted names of the entries of `dir` that pass `keep`.
fn entries(dir: &Path, keep: impl Fn(&fs::DirEntry) -> bool) -> Vec<String> {
    let mut out: Vec<String> = match fs::read_dir(dir) {
        Ok(e) => e
            .filter_map(|e| e.ok())
            .filter(|e| keep(e))
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .collect(),
        Err(_) => Vec::new(),
    };
    out.sort();
    out
}

fn is_dir(e: &fs::DirEntry) -> bool {
    e.path().is_dir()
}

/// Lines of the domains file the runner takes as a domain: everything but
/// empty lines and lines starting with `#`.
fn domain_count(file: &Path) -> Option<usize> {
    let text = fs::read_to_string(file).ok()?;
    Some(text.lines().filter(|l| !l.is_empty() && !l.starts_with('#')).count())
}

/// `(tool, profile, path)` for every state profile under the state root. A
/// tool is any directory there except the toolbox, which shares the root by
/// default; the runners create `<tool>/<profile>` and nothing else at that
/// depth.
fn state_profiles(root: &Path, toolbox: &Path) -> Vec<(String, String, PathBuf)> {
    let mut out = Vec::new();
    for tool in entries(root, is_dir) {
        let dir = root.join(&tool);
        if dir == toolbox {
            continue;
        }
        for profile in entries(&dir, is_dir) {
            let path = dir.join(&profile);
            out.push((tool.clone(), profile, path));
        }
    }
    out
}

pub fn run(layout: &Layout) -> Result<()> {
    section("version", env!("CARGO_PKG_VERSION"));
    match env::current_exe() {
        Ok(exe) => row("binary", &exe.display().to_string()),
        Err(e) => row("binary", &format!("unknown ({e})")),
    }

    println!();
    let (runner_dir, runners) = launch::runners();
    match &runner_dir {
        Some(d) => section("runners", &format!("{} (${})", shown(d), launch::RUNNER_DIR_ENV)),
        None => section("runners", "looked up on PATH"),
    }
    if runners.is_empty() {
        println!("    (none found)");
    }
    for (tool, path) in &runners {
        row(tool, &shown(path));
    }

    println!();
    let (root, root_source) = paths::state_root();
    section("state", &format!("{} ({root_source})", shown(&root)));
    let domains = root.join("domains");
    match domain_count(&domains) {
        Some(n) => row("domains", &format!("{} ({n} listed)", domains.display())),
        None => row("domains", &format!("{} (absent)", domains.display())),
    }
    for (tool, profile, path) in state_profiles(&root, &layout.dir) {
        row(&tool, &format!("{profile}  {}", path.display()));
    }

    println!();
    section("toolbox", &format!("{} ({})", shown(&layout.dir), layout.dir_source));
    row("profile", &link(&layout.profile()));
    row("current", &link(&layout.current()));
    let bins = entries(&layout.current().join("bin"), |_| true);
    row("commands", &format!("{} on the jail PATH", bins.len()));
    let leases = entries(&layout.leases(), |_| true);
    row(
        "leases",
        &format!(
            "{} ({} leased, period {})",
            layout.leases().display(),
            leases.len(),
            util::human_duration(layout.lease_period)
        ),
    );
    row("flake", &layout.flake);

    println!();
    section("runtime", &shown(&layout.runtime));
    row("brokers", &shown(&layout.brokers()));
    let registry = Registry::new(layout.runtime.clone());
    let current = registry.current_pid();
    let sessions = registry.locations();
    if sessions.is_empty() {
        row("sessions", "none live");
    }
    for s in &sessions {
        let pid = s.pid.to_string();
        let mark = if current.as_deref() == Some(pid.as_str()) { " (current)" } else { "" };
        println!();
        section("session", &format!("pid {pid}{mark}  {}  {}", s.tool, s.workspace));
        match &s.rundir {
            Some(d) => row("rundir", &shown(d)),
            None => row("rundir", "unknown, the state record names no launcher"),
        }
        row("broker", &shown(&s.broker));
    }

    println!();
    println!("environment");
    for key in ENV_VARS {
        match env::var_os(key) {
            Some(v) => println!("    {key}={}", v.to_string_lossy()),
            None => println!("    {key} (unset)"),
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(tag: &str) -> PathBuf {
        let dir = env::temp_dir().join(format!("llm-custody-info-{}-{tag}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("temp dir");
        dir
    }

    #[test]
    fn state_profiles_skip_the_toolbox_and_loose_files() {
        let root = scratch("state");
        fs::create_dir_all(root.join("pi/default")).unwrap();
        fs::create_dir_all(root.join("pi/work")).unwrap();
        fs::create_dir_all(root.join("claude/default")).unwrap();
        fs::create_dir_all(root.join("toolbox/leases")).unwrap();
        fs::write(root.join("domains"), "example.org\n").unwrap();

        let found: Vec<(String, String)> = state_profiles(&root, &root.join("toolbox"))
            .into_iter()
            .map(|(t, p, _)| (t, p))
            .collect();
        let want: Vec<(String, String)> =
            [("claude", "default"), ("pi", "default"), ("pi", "work")]
                .iter()
                .map(|(t, p)| (t.to_string(), p.to_string()))
                .collect();
        assert_eq!(found, want);
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn the_domains_file_is_counted_the_way_it_is_read() {
        let root = scratch("domains");
        let file = root.join("domains");
        fs::write(&file, "# mine\nexample.org\n\ngithub.com\n").unwrap();
        assert_eq!(domain_count(&file), Some(2));
        assert_eq!(domain_count(&root.join("nosuch")), None);
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn a_dangling_link_is_told_apart_from_an_absent_one() {
        let root = scratch("links");
        let dangling = root.join("current");
        std::os::unix::fs::symlink("/nix/store/gone", &dangling).unwrap();
        assert!(link(&dangling).ends_with("(dangling)"));
        assert!(link(&root.join("nosuch")).ends_with("(absent)"));
        let _ = fs::remove_dir_all(&root);
    }
}
