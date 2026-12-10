#![cfg(unix)]
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, SystemProcessRunner};
use std::{os::fd::OwnedFd, time::Duration};
use tokio_util::sync::CancellationToken;

#[test]
fn validation_and_environment() {
    let mut spec = CommandSpec::new("relative");
    assert!(matches!(
        spec.validate(),
        Err(ProcrunError::InvalidCommand(_))
    ));
    spec.path = "/bin/cat".into();
    spec.args.push("bad\0arg".into());
    assert!(spec.validate().is_err());
    spec.args.clear();
    spec.unset_env = vec!["A".into(), "B".into()];
    spec.env = vec![("B".into(), "override".into())];
    assert_eq!(
        spec.resolve_env(&[("A".into(), "1".into()), ("B".into(), "2".into())]),
        vec![("B".into(), "override".into())]
    );
    spec.env.push(("A=B".into(), "x".into()));
    assert!(spec.validate().is_err());
}

#[tokio::test]
async fn stdin_output_caps_and_invalid_utf8() {
    let mut spec = CommandSpec::new("/bin/cat");
    spec.stdin = Some(vec![0xff; 256 * 1024]);
    spec.stdout_limit = Some(1024);
    let result = SystemProcessRunner
        .run(spec, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(result.exit_code, 0);
    assert_eq!(result.stdout.len(), 1024);
    assert_eq!(result.stdout_retained_bytes, 1024);
    assert!(result.stdout_invalid_utf8);
}

#[tokio::test]
async fn streams_more_than_eight_mib_to_child() {
    use tokio::io::AsyncReadExt;
    let size = 9 * 1024 * 1024;
    let mut spec = CommandSpec::new("/usr/bin/wc");
    spec.args.push("-c".into());
    spec.stdin_stream = Some(Box::new(tokio::io::repeat(b'x').take(size)));
    let result = SystemProcessRunner
        .run(spec, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(result.exit_code, 0);
    assert_eq!(
        String::from_utf8(result.stdout).unwrap().trim(),
        size.to_string()
    );
}

#[tokio::test]
async fn cancellation_deadline_and_limit() {
    let cancel = CancellationToken::new();
    cancel.cancel();
    assert!(matches!(
        SystemProcessRunner
            .run(CommandSpec::new("/bin/sleep"), cancel)
            .await,
        Err(ProcrunError::Cancelled)
    ));
    let mut spec = CommandSpec::new("/bin/sleep");
    spec.args.push("60".into());
    spec.deadline = Some(chrono::Utc::now() + chrono::Duration::milliseconds(100));
    assert!(matches!(
        SystemProcessRunner
            .run(spec, CancellationToken::new())
            .await,
        Err(ProcrunError::Timeout)
    ));
    let mut spec = CommandSpec::new("/usr/bin/yes");
    spec.output_limit = Some(2048);
    spec.stdout_limit = Some(4096);
    let result = SystemProcessRunner
        .run(spec, CancellationToken::new())
        .await
        .unwrap();
    assert!(result.truncated);
    assert_eq!(result.survivors, 0);
}

#[tokio::test]
async fn extra_file_and_interactive() {
    let file = tempfile::tempfile().unwrap();
    use std::io::{Seek, Write};
    let mut file = file;
    file.write_all(b"hello-fd3").unwrap();
    file.rewind().unwrap();
    let mut spec = CommandSpec::new("/bin/cat");
    spec.args.push("/dev/fd/3".into());
    spec.extra_files.push(OwnedFd::from(file));
    let result = SystemProcessRunner
        .run(spec, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(result.stdout, b"hello-fd3");
    let mut child = SystemProcessRunner
        .spawn_interactive(CommandSpec::new("/bin/cat"))
        .unwrap();
    child.write_stdin(b"hello\n").await.unwrap();
    assert_eq!(
        child.read_stdout_line().await.unwrap().as_deref(),
        Some("hello\n")
    );
    child.shutdown(Duration::from_millis(20)).await.unwrap();
}

// The normal-exit case deliberately orphans the child so the runner must sweep it.
#[allow(clippy::zombie_processes)]
#[test]
#[ignore]
fn tree_fixture() {
    let mut child = std::process::Command::new("/bin/sleep")
        .arg("60")
        .spawn()
        .unwrap();
    std::fs::write(
        std::env::var("PROCRUN_PID_FILE").unwrap(),
        child.id().to_string(),
    )
    .unwrap();
    if std::env::var("PROCRUN_EXIT_LEADER").is_err() {
        let _ = child.wait();
    }
}

#[tokio::test]
async fn live_cancel_waits_for_group_cleanup() {
    let dir = tempfile::tempdir().unwrap();
    let pid_file = dir.path().join("pid");
    let mut spec = CommandSpec::new(std::env::current_exe().unwrap());
    spec.args = vec![
        "--ignored".into(),
        "--exact".into(),
        "tree_fixture".into(),
        "--nocapture".into(),
    ];
    spec.env.push((
        "PROCRUN_PID_FILE".into(),
        pid_file.to_string_lossy().into_owned(),
    ));
    let cancel = CancellationToken::new();
    let token = cancel.clone();
    let task = tokio::spawn(async move { SystemProcessRunner.run(spec, token).await });
    for _ in 0..100 {
        if pid_file.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    let pid: i32 = std::fs::read_to_string(&pid_file).unwrap().parse().unwrap();
    cancel.cancel();
    assert!(matches!(task.await.unwrap(), Err(ProcrunError::Cancelled)));
    assert_eq!(
        rustix::process::test_kill_process(rustix::process::Pid::from_raw(pid).unwrap()),
        Err(rustix::io::Errno::SRCH)
    );
}

#[tokio::test]
async fn normal_exit_sweeps_pipe_holding_grandchild() {
    let dir = tempfile::tempdir().unwrap();
    let pid_file = dir.path().join("pid");
    let mut spec = CommandSpec::new(std::env::current_exe().unwrap());
    spec.args = vec![
        "--ignored".into(),
        "--exact".into(),
        "tree_fixture".into(),
        "--nocapture".into(),
    ];
    spec.env.push((
        "PROCRUN_PID_FILE".into(),
        pid_file.to_string_lossy().into_owned(),
    ));
    spec.env.push(("PROCRUN_EXIT_LEADER".into(), "1".into()));
    let result = tokio::time::timeout(
        Duration::from_secs(4),
        SystemProcessRunner.run(spec, CancellationToken::new()),
    )
    .await
    .unwrap()
    .unwrap();
    assert!(String::from_utf8_lossy(&result.stdout).contains("1 passed"));
    assert_eq!(result.survivors, 0);
    let pid: i32 = std::fs::read_to_string(pid_file).unwrap().parse().unwrap();
    assert_eq!(
        rustix::process::test_kill_process(rustix::process::Pid::from_raw(pid).unwrap()),
        Err(rustix::io::Errno::SRCH)
    );
}

#[tokio::test]
async fn extra_file_closes_in_parent_while_child_runs() {
    use std::os::unix::net::UnixStream;
    use tokio::io::AsyncReadExt;
    let (reader, writer) = UnixStream::pair().unwrap();
    reader.set_nonblocking(true).unwrap();
    let mut reader = tokio::net::UnixStream::from_std(reader).unwrap();
    let mut spec = CommandSpec::new("/bin/sh");
    spec.args = vec!["-c".into(), "exec 3>&-; sleep 2".into()];
    spec.extra_files.push(writer.into());
    let task = tokio::spawn(async move {
        SystemProcessRunner
            .run(spec, CancellationToken::new())
            .await
    });
    let mut byte = [0];
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(1), reader.read(&mut byte))
            .await
            .unwrap()
            .unwrap(),
        0
    );
    task.await.unwrap().unwrap();
}

#[tokio::test]
async fn newline_free_callback_is_bounded() {
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };
    let largest = Arc::new(AtomicUsize::new(0));
    let observed = largest.clone();
    let mut spec = CommandSpec::new("/bin/cat");
    spec.stdin = Some(vec![b'x'; 256 * 1024]);
    spec.stdout_limit = Some(1024);
    spec.output_limit = None;
    spec.on_line = Some(Arc::new(move |_, bytes| {
        observed.fetch_max(bytes.len(), Ordering::Relaxed);
    }));
    let result = SystemProcessRunner
        .run(spec, CancellationToken::new())
        .await
        .unwrap();
    assert!(result.truncated);
    assert!(largest.load(Ordering::Relaxed) <= 1024);
}
