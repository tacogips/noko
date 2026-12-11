//! Experimental host-side witness for a browser launch's outer PID namespace.
//!
//! Acquire before sending bridge configuration. A lifecycle owner must retain the
//! witness and stage until exit is proved; this API does not own that lifecycle.
use noko_procrun::InteractiveChild;
use rustix::{
    event::{PollFd, PollFlags, Timespec, poll},
    process::{Pid, PidfdFlags, pidfd_open},
};
use std::{
    fs::{self, File},
    io,
    os::{fd::OwnedFd, unix::fs::MetadataExt},
    thread,
    time::{Duration, Instant},
};

/// Pins the exact namespace init and its PID namespace in the kernel.
pub struct BrowserNamespaceWitness {
    init: OwnedFd,
    _namespace: File,
}

impl BrowserNamespaceWitness {
    /// Returns true only when the retained init pidfd reports process exit.
    pub fn exited(&self) -> io::Result<bool> {
        exited(&self.init)
    }
}

/// Acquire a witness from the directly owned launcher, before configuring the guest.
///
/// This synchronous operation is bounded by `deadline`. Failure is inconclusive:
/// callers must retain the stage and stop the launcher without treating it as proof.
pub fn acquire(child: &InteractiveChild, deadline: Instant) -> io::Result<BrowserNamespaceWitness> {
    check_deadline(deadline)?;
    let pid = child.live_child_id().ok_or_else(invalid)?;
    let launcher = pin(pid)?;
    let self_ns = fs::metadata("/proc/self/ns/pid")?;
    let launcher_ns = fs::metadata(format!("/proc/{pid}/ns/pid"))?;
    if (self_ns.dev(), self_ns.ino()) != (launcher_ns.dev(), launcher_ns.ino()) {
        return Err(invalid());
    }
    loop {
        check_deadline(deadline)?;
        if exited(&launcher.fd)? || observe(pid)? != launcher.identity {
            return Err(invalid());
        }
        if let Some(witness) = attempt(&launcher, (self_ns.dev(), self_ns.ino()))? {
            check_deadline(deadline)?;
            return Ok(witness);
        }
        thread::sleep(
            Duration::from_millis(5).min(deadline.saturating_duration_since(Instant::now())),
        );
    }
}

fn check_deadline(deadline: Instant) -> io::Result<()> {
    if Instant::now() >= deadline {
        Err(io::Error::new(
            io::ErrorKind::TimedOut,
            "namespace witness acquisition timed out",
        ))
    } else {
        Ok(())
    }
}

#[derive(Debug, PartialEq, Eq)]
struct Identity {
    parent: u32,
    start: u64,
    nspid: Vec<u32>,
}
struct Pinned {
    pid: u32,
    fd: OwnedFd,
    identity: Identity,
}
fn invalid() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, "inconclusive process identity")
}
fn pin(pid: u32) -> io::Result<Pinned> {
    let raw = i32::try_from(pid)
        .ok()
        .and_then(Pid::from_raw)
        .ok_or_else(invalid)?;
    let fd = pidfd_open(raw, PidfdFlags::empty()).map_err(io::Error::from)?;
    let identity = observe(pid)?;
    if exited(&fd)? {
        return Err(invalid());
    }
    Ok(Pinned { pid, fd, identity })
}
fn exited(fd: &OwnedFd) -> io::Result<bool> {
    let mut fds = [PollFd::new(fd, PollFlags::IN)];
    let count = poll(
        &mut fds,
        Some(&Timespec {
            tv_sec: 0,
            tv_nsec: 0,
        }),
    )
    .map_err(io::Error::from)?;
    if count == 0 {
        return Ok(false);
    }
    if fds[0].revents().contains(PollFlags::IN) {
        Ok(true)
    } else {
        Err(invalid())
    }
}
fn observe(pid: u32) -> io::Result<Identity> {
    let stat = fs::read_to_string(format!("/proc/{pid}/stat"))?;
    let status = fs::read_to_string(format!("/proc/{pid}/status"))?;
    parse_identity(pid, &stat, &status)
}
fn parse_identity(pid: u32, stat: &str, status: &str) -> io::Result<Identity> {
    let tail = stat.rsplit_once(") ").ok_or_else(invalid)?.1;
    let fields: Vec<_> = tail.split_whitespace().collect();
    let parent = fields
        .get(1)
        .ok_or_else(invalid)?
        .parse()
        .map_err(|_| invalid())?;
    let start = fields
        .get(19)
        .ok_or_else(invalid)?
        .parse()
        .map_err(|_| invalid())?;
    let nspid = status
        .lines()
        .find_map(|line| line.strip_prefix("NSpid:"))
        .ok_or_else(invalid)?
        .split_whitespace()
        .map(|v| v.parse().map_err(|_| invalid()))
        .collect::<io::Result<Vec<u32>>>()?;
    if nspid.is_empty() || nspid[0] != pid {
        return Err(invalid());
    }
    Ok(Identity {
        parent,
        start,
        nspid,
    })
}
fn attempt(launcher: &Pinned, host_ns: (u64, u64)) -> io::Result<Option<BrowserNamespaceWitness>> {
    let mut chain = Vec::new();
    let mut parent = launcher.pid;
    // Follow only the unique directly owned descendant chain; never scan /proc.
    for _ in 0..4 {
        let children = fs::read_to_string(format!("/proc/{parent}/task/{parent}/children"))?;
        let ids = children
            .split_whitespace()
            .map(|v| v.parse::<u32>().map_err(|_| invalid()))
            .collect::<io::Result<Vec<_>>>()?;
        if ids.is_empty() {
            return Ok(None);
        }
        if ids.len() != 1 {
            return Err(invalid());
        }
        let next = pin(ids[0])?;
        if next.identity.parent != parent {
            return Err(invalid());
        }
        let is_init = next.identity.nspid.len() == launcher.identity.nspid.len() + 1
            && next.identity.nspid.last() == Some(&1);
        parent = next.pid;
        chain.push(next);
        if is_init {
            let init = chain.last().ok_or_else(invalid)?;
            let namespace = File::open(format!("/proc/{}/ns/pid", init.pid))?;
            let meta = namespace.metadata()?;
            if (meta.dev(), meta.ino()) == host_ns {
                return Err(invalid());
            }
            // Revalidate every pinned identity and edge after opening the namespace.
            let mut previous = launcher;
            for node in &chain {
                if exited(&previous.fd)?
                    || observe(previous.pid)? != previous.identity
                    || exited(&node.fd)?
                    || observe(node.pid)? != node.identity
                    || node.identity.parent != previous.pid
                {
                    return Err(invalid());
                }
                previous = node;
            }
            let init = chain.pop().ok_or_else(invalid)?;
            return Ok(Some(BrowserNamespaceWitness {
                init: init.fd,
                _namespace: namespace,
            }));
        }
        let intermediate = chain.last().ok_or_else(invalid)?;
        let meta = fs::metadata(format!("/proc/{}/ns/pid", intermediate.pid))?;
        if intermediate.identity.nspid.len() != launcher.identity.nspid.len()
            || (meta.dev(), meta.ino()) != host_ns
            || exited(&intermediate.fd)?
            || observe(intermediate.pid)? != intermediate.identity
        {
            return Err(invalid());
        }
    }
    Err(invalid())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_stat_with_parentheses_and_rejects_mismatched_pid() {
        let stat = "42 (name ) with spaces) S 7 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 1234";
        let status = "Name: test\nNSpid:\t42\t1\n";
        let identity = parse_identity(42, stat, status).unwrap();
        assert_eq!(identity.parent, 7);
        assert_eq!(identity.start, 1234);
        assert_eq!(identity.nspid, [42, 1]);
        assert!(parse_identity(43, stat, status).is_err());
        assert!(parse_identity(42, "malformed", status).is_err());
    }

    #[test]
    fn pidfd_stays_bound_after_child_exit() {
        let mut child = std::process::Command::new("/bin/cat")
            .stdin(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        let pinned = pin(child.id()).unwrap();
        assert!(!exited(&pinned.fd).unwrap());
        drop(child.stdin.take());
        assert!(child.wait().unwrap().success());
        assert!(exited(&pinned.fd).unwrap());
    }

    #[test]
    fn pidfd_pins_a_live_identity() {
        let pinned = pin(std::process::id()).unwrap();
        assert!(!exited(&pinned.fd).unwrap());
        assert_eq!(observe(pinned.pid).unwrap(), pinned.identity);
    }

    #[tokio::test]
    #[ignore = "requires native Linux Bubblewrap and authorized unprivileged user namespaces"]
    async fn real_bubblewrap_witness_tracks_namespace_init_exit() {
        use crate::{
            HostPaths, NetworkPolicy, PluginRootAccess, SandboxBackend, SandboxIpcProfile,
            SandboxPolicy,
        };
        use noko_procrun::{CommandSpec, SystemProcessRunner};
        use std::{collections::HashMap, os::unix::fs::PermissionsExt};

        let root = tempfile::tempdir_in("/tmp").unwrap();
        let base = root.path().canonicalize().unwrap();
        let host = HostPaths {
            app_root: base.join("app"),
            owner_home: base.join("owner"),
            state_dir: base.join("state"),
        };
        let work = base.join("work");
        for path in [&host.app_root, &host.owner_home, &host.state_dir, &work] {
            fs::create_dir(path).unwrap();
        }
        for path in ["home", "tmp"] {
            let path = host.state_dir.join(path);
            fs::create_dir(&path).unwrap();
            fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let policy = SandboxPolicy {
            backend: SandboxBackend::Bubblewrap,
            ipc: SandboxIpcProfile::GeneralCommand,
            network: NetworkPolicy::Denied,
            working_dir: work,
            read_paths: vec![],
            write_paths: vec![],
            deny_write_paths: Vec::new(),
            credential_paths: vec![],
            environment: HashMap::new(),
        };
        let (command, _admitted) = crate::bubblewrap::prepare_browser(
            &policy,
            &host,
            CommandSpec::new("/usr/bin/cat"),
            PluginRootAccess::Writable,
        )
        .unwrap();
        let mut child = SystemProcessRunner.spawn_interactive(command).unwrap();
        assert_eq!(
            acquire(&child, Instant::now()).err().unwrap().kind(),
            io::ErrorKind::TimedOut
        );
        let witness = acquire(&child, Instant::now() + Duration::from_secs(10)).unwrap();
        assert!(!witness.exited().unwrap());
        child.close_stdin();
        let status = tokio::time::timeout(Duration::from_secs(10), child.wait_for_exit())
            .await
            .expect("launcher did not exit before deadline")
            .unwrap();
        assert!(status.success());
        tokio::time::timeout(Duration::from_secs(3), async {
            while !witness
                .exited()
                .expect("could not poll namespace init pidfd")
            {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("namespace init did not exit before deadline");
    }
}
