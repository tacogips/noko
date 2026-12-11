use crate::ParityError;
use std::{
    net::TcpListener,
    thread,
    time::{Duration, Instant},
};

pub(super) fn wait_released(port: u16, deadline: Instant) -> Result<(), ParityError> {
    loop {
        if TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, port)).is_ok() {
            return Ok(());
        }
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Err(ParityError::Invalid("daemon port not released".into()));
        }
        thread::sleep(remaining.min(Duration::from_millis(10)));
    }
}

// A connection alone is insufficient: another process may have taken the port
// after allocation. Accept only a listener belonging to the child's group.
fn owned_listener(port: u16, group: u32) -> Result<bool, ParityError> {
    use std::process::Command;
    let output = Command::new("lsof")
        .args(["-nP", &format!("-iTCP:{port}"), "-sTCP:LISTEN", "-Fp"])
        .output()?;
    for line in String::from_utf8_lossy(&output.stdout).lines() {
        let Some(pid) = line.strip_prefix('p').and_then(|v| v.parse::<u32>().ok()) else {
            continue;
        };
        let output = Command::new("ps")
            .args(["-o", "pgid=", "-p", &pid.to_string()])
            .output()?;
        if String::from_utf8_lossy(&output.stdout)
            .trim()
            .parse::<u32>()
            .ok()
            == Some(group)
        {
            return Ok(true);
        }
    }
    Ok(false)
}

pub(super) fn wait_ready(
    running: &mut super::Running,
    home: &crate::sandbox::IsolatedHome,
    ready: &Option<String>,
    port: Option<u16>,
    timeout: Duration,
) -> Result<(), ParityError> {
    if ready.is_none() && port.is_none() {
        return Err(ParityError::Invalid(
            "daemon requires a ready file or port".into(),
        ));
    }
    let file = ready
        .as_ref()
        .map(|p| super::checked_path(&home.path("project"), p))
        .transpose()?;
    let deadline = Instant::now() + timeout;
    loop {
        if running.child.try_wait()?.is_some() {
            return Err(ParityError::Invalid("daemon exited before ready".into()));
        }
        let ready_file = file.as_ref().is_some_and(|p| p.is_file());
        let ready_port = match port {
            Some(p) => owned_listener(p, running.child.id())?,
            None => false,
        };
        if (ready_file || ready_port) && running.child.try_wait()?.is_none() {
            return Ok(());
        }
        if Instant::now() >= deadline {
            return Err(ParityError::Invalid("daemon readiness timed out".into()));
        }
        thread::sleep(Duration::from_millis(10));
    }
}
