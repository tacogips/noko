use crate::ParityError;
use std::{path::Path, process::Command};

/// Outbound network is limited to loopback, plus unix sockets that live inside
/// a harness case root (`noko-parity-<pid>-<n>`), which a daemon needs to
/// probe its own control socket on restart. Host daemon sockets stay denied.
const PROFILE: &str = concat!(
    "(version 1)(allow default)(deny network-outbound)",
    "(allow network-outbound (remote ip \"localhost:*\"))",
    "(allow network-outbound (remote unix-socket (regex #\"^/private/tmp/noko-parity-[0-9]+-[0-9]+/\")))",
    "(allow network-outbound (remote unix-socket (regex #\"/target/noko-parity-[0-9]+-[0-9]+/\")))",
);

pub fn command(program: &Path) -> Result<Command, ParityError> {
    if !Path::new("/usr/bin/sandbox-exec").is_file() {
        return Err(ParityError::Invalid(
            "inconclusive: sandbox-exec unavailable".into(),
        ));
    }
    let mut command = Command::new("/usr/bin/sandbox-exec");
    command.args(["-p", PROFILE]);
    command.arg(program);
    Ok(command)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::net::UnixListener;

    #[test]
    fn unix_connects_are_limited_to_case_roots() {
        let connect = |socket: &Path| {
            let _listener = UnixListener::bind(socket).expect("bind");
            command(Path::new("/usr/bin/nc"))
                .expect("command")
                // `-z` does not work with `-U`; `-w` ends the idle session.
                .args(["-U", "-w", "1"])
                .arg(socket)
                .stdin(std::process::Stdio::null())
                .status()
                .expect("nc")
                .success()
        };
        let reachable = |name: String| {
            let directory = Path::new("/tmp").join(name);
            std::fs::create_dir(&directory).expect("directory");
            let connected = connect(&directory.join("s"));
            std::fs::remove_dir_all(&directory).expect("cleanup");
            connected
        };
        let pid = std::process::id();
        assert!(
            reachable(format!("noko-parity-{pid}-999999")),
            "a socket inside a case root must be reachable"
        );
        assert!(
            !reachable(format!("nk-guard-probe-{pid}")),
            "other sockets stay denied"
        );
    }
}
