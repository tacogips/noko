#![cfg(unix)]

use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, SystemProcessRunner};
use std::{
    io::{Seek, Write},
    os::fd::OwnedFd,
    time::Duration,
};
use tokio_util::sync::CancellationToken;

fn fixture(pid_file: &std::path::Path) -> CommandSpec {
    let mut spec = CommandSpec::new(std::env::current_exe().unwrap());
    spec.args = vec![
        "--ignored".into(),
        "--exact".into(),
        "process_fixture".into(),
        "--nocapture".into(),
    ];
    spec.env.push((
        "FIXTURE_PID_FILE".into(),
        pid_file.to_string_lossy().into_owned(),
    ));
    spec
}

// The escaped holder deliberately outlives its leader; the test owns its cleanup.
#[allow(clippy::zombie_processes)]
#[test]
#[ignore]
fn process_fixture() {
    if std::env::var_os("FIXTURE_OUTPUT").is_some() {
        let mut out = std::io::stdout().lock();
        for _ in 0..64 {
            if out.write_all(&[b'x'; 16384]).is_err() {
                break;
            }
        }
        std::thread::sleep(Duration::from_secs(60));
    } else if std::env::var_os("FIXTURE_ESCAPED").is_some() {
        rustix::process::setsid().unwrap();
        std::fs::write(
            std::env::var_os("FIXTURE_PID_FILE").unwrap(),
            std::process::id().to_string(),
        )
        .unwrap();
        std::thread::sleep(Duration::from_secs(60));
    } else if std::env::var_os("FIXTURE_ESCAPE").is_some() {
        let _child = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--ignored", "--exact", "process_fixture", "--nocapture"])
            .env_remove("FIXTURE_ESCAPE")
            .env("FIXTURE_ESCAPED", "1")
            .spawn()
            .unwrap();
        let path = std::env::var_os("FIXTURE_PID_FILE").unwrap();
        for _ in 0..200 {
            if std::path::Path::new(&path).exists() {
                return;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        panic!("escaped fixture did not start");
    } else if std::env::var_os("FIXTURE_LEADER").is_some() {
        let mut child = std::process::Command::new("/bin/sleep")
            .arg("60")
            .spawn()
            .unwrap();
        std::fs::write(
            std::env::var_os("FIXTURE_PID_FILE").unwrap(),
            child.id().to_string(),
        )
        .unwrap();
        let _ = child.wait();
    } else {
        std::fs::write(
            std::env::var_os("FIXTURE_PID_FILE").unwrap(),
            std::process::id().to_string(),
        )
        .unwrap();
        std::thread::sleep(Duration::from_secs(60));
    }
}

async fn read_pid(path: &std::path::Path) -> rustix::process::Pid {
    for _ in 0..200 {
        if let Ok(s) = std::fs::read_to_string(path)
            && let Ok(pid) = s.parse::<i32>()
        {
            return rustix::process::Pid::from_raw(pid).unwrap();
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    panic!("fixture did not report its PID")
}

#[test]
fn validation_rejects_nul_and_invalid_environment() {
    use std::os::unix::ffi::OsStringExt;
    let mut spec = CommandSpec::new(std::ffi::OsString::from_vec(b"/bad\0path".to_vec()));
    assert!(matches!(
        spec.validate(),
        Err(ProcrunError::InvalidCommand(_))
    ));
    spec.path = "/bin/cat".into();
    for (key, value) in [("", "x"), ("A=B", "x"), ("A", "x\0y"), ("A\0B", "x")] {
        spec.env = vec![(key.into(), value.into())];
        assert!(matches!(
            spec.validate(),
            Err(ProcrunError::InvalidCommand(_))
        ));
    }
    spec.env.clear();
    spec.dir = Some(std::ffi::OsString::from_vec(b"/bad\0dir".to_vec()).into());
    assert!(matches!(
        spec.validate(),
        Err(ProcrunError::InvalidCommand(_))
    ));
    spec.dir = None;
    spec.inherit_env = false;
    spec.env = vec![("A".into(), "one".into()), ("A".into(), "two".into())];
    assert_eq!(
        spec.resolve_env(&[("B".into(), "ignored".into())]),
        vec![("A".into(), "two".into())]
    );
}

#[tokio::test]
async fn deadline_waits_for_grandchild() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("pid");
    let mut spec = fixture(&path);
    spec.env.push(("FIXTURE_LEADER".into(), "1".into()));
    spec.deadline = Some(chrono::Utc::now() + chrono::Duration::seconds(2));
    let task = tokio::spawn(async move {
        SystemProcessRunner
            .run(spec, CancellationToken::new())
            .await
    });
    let pid = read_pid(&path).await;
    assert!(matches!(task.await.unwrap(), Err(ProcrunError::Timeout)));
    assert_eq!(
        rustix::process::test_kill_process(pid),
        Err(rustix::io::Errno::SRCH)
    );
}

// This fixture runs in a separate process with standard streams occupying 0..2.
#[test]
#[ignore]
fn descriptor_collision_fixture() {
    use std::os::fd::AsRawFd;
    let mut first = tempfile::tempfile().unwrap();
    let mut second = tempfile::tempfile().unwrap();
    assert_eq!((first.as_raw_fd(), second.as_raw_fd()), (3, 4));
    first.write_all(b"first").unwrap();
    second.write_all(b"second").unwrap();
    first.rewind().unwrap();
    second.rewind().unwrap();
    let mut spec = CommandSpec::new("/bin/cat");
    spec.args = vec!["/dev/fd/3".into(), "/dev/fd/4".into()];
    // Mapping 4 -> 3 followed by 3 -> 4 would clobber the second source.
    spec.extra_files = vec![OwnedFd::from(second), OwnedFd::from(first)];
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    let result = runtime
        .block_on(SystemProcessRunner.run(spec, CancellationToken::new()))
        .unwrap();
    assert_eq!(result.stdout, b"secondfirst");
}

#[test]
fn multiple_descriptors_keep_their_order() {
    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .args([
            "--ignored",
            "--exact",
            "descriptor_collision_fixture",
            "--nocapture",
        ])
        .stdin(std::process::Stdio::null())
        .output()
        .unwrap();
    assert!(output.status.success());
    assert!(String::from_utf8_lossy(&output.stdout).contains("1 passed"));
}

#[tokio::test]
async fn interactive_drop_kills_child() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("pid");
    let child = SystemProcessRunner
        .spawn_interactive(fixture(&path))
        .unwrap();
    let pid = read_pid(&path).await;
    drop(child);
    for _ in 0..200 {
        if rustix::process::test_kill_process(pid) == Err(rustix::io::Errno::SRCH) {
            return;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    panic!("interactive child survived drop");
}

#[tokio::test]
async fn escaped_pipe_holder_has_bounded_drain() {
    struct KillOnDrop(rustix::process::Pid);
    impl Drop for KillOnDrop {
        fn drop(&mut self) {
            let _ = rustix::process::kill_process(self.0, rustix::process::Signal::KILL);
        }
    }
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("pid");
    let mut spec = fixture(&path);
    spec.env.push(("FIXTURE_ESCAPE".into(), "1".into()));
    let task = tokio::spawn(async move {
        SystemProcessRunner
            .run(spec, CancellationToken::new())
            .await
    });
    let _cleanup = KillOnDrop(read_pid(&path).await);
    let result = tokio::time::timeout(Duration::from_secs(4), task)
        .await
        .expect("drain exceeded deadline")
        .unwrap();
    let result = result.expect("fixture failed");
    assert!(String::from_utf8_lossy(&result.stdout).contains("1 passed"));
}

#[tokio::test]
async fn combined_output_limit_bounds_retained_and_line_data() {
    let dir = tempfile::tempdir().unwrap();
    let mut spec = fixture(&dir.path().join("unused"));
    spec.env.push(("FIXTURE_OUTPUT".into(), "1".into()));
    spec.output_limit = Some(2048);
    let lines = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let observed = lines.clone();
    spec.on_line = Some(std::sync::Arc::new(move |_, data| {
        observed.fetch_add(data.len(), std::sync::atomic::Ordering::Relaxed);
    }));
    let result = SystemProcessRunner
        .run(spec, CancellationToken::new())
        .await
        .unwrap();
    assert!(result.truncated);
    assert_eq!(result.survivors, 0);
    assert!(result.stdout.len() + result.stderr.len() <= 2048);
    assert!(lines.load(std::sync::atomic::Ordering::Relaxed) <= 2048);
}

#[tokio::test]
async fn interactive_shutdown_is_idempotent() {
    let mut child = SystemProcessRunner
        .spawn_interactive(CommandSpec::new("/bin/cat"))
        .unwrap();
    child.shutdown(Duration::from_millis(20)).await.unwrap();
    tokio::time::timeout(
        Duration::from_millis(200),
        child.shutdown(Duration::from_secs(2)),
    )
    .await
    .expect("second shutdown waited again")
    .unwrap();
    drop(child);
}
