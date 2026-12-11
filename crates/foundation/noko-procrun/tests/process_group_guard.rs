#![cfg(unix)]

use noko_procrun::{
    CommandSpec, MAX_LINE_BYTES, ProcessRunner, ProcrunError, SystemProcessRunner,
    TerminationProfile,
};
use rustix::{
    io::Errno,
    process::{Pid, Signal, kill_process, test_kill_process},
};
use std::{
    path::Path,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

/// Kills a descendant that a failing (or `AwaitOwner`) test left running.
struct KillOnDrop(Pid);
impl Drop for KillOnDrop {
    fn drop(&mut self) {
        let _ = kill_process(self.0, Signal::KILL);
    }
}

fn shell(script: &str, pid_file: &Path) -> CommandSpec {
    let mut spec = CommandSpec::new("/bin/sh");
    spec.args = vec![
        "-c".into(),
        script.into(),
        "sh".into(),
        pid_file.to_string_lossy().into_owned(),
    ];
    spec
}

// The descendant publishes its PID atomically once its signal disposition is set.
const TREE: &str = "sleep 30 & echo $! > \"$1.tmp\"; mv \"$1.tmp\" \"$1\"; wait";
const STUBBORN_TREE: &str =
    "(trap '' TERM; exec sleep 30) & echo $! > \"$1.tmp\"; sleep 0.2; mv \"$1.tmp\" \"$1\"; wait";

async fn read_pid(path: &Path) -> Pid {
    for _ in 0..1000 {
        if let Ok(text) = std::fs::read_to_string(path)
            && let Ok(pid) = text.trim().parse::<i32>()
        {
            return Pid::from_raw(pid).unwrap();
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    panic!("fixture did not report its PID")
}

async fn assert_stops(pid: Pid) {
    for _ in 0..500 {
        if test_kill_process(pid) == Err(Errno::SRCH) {
            return;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    panic!("descendant was orphaned")
}

#[tokio::test]
async fn dropping_the_run_future_kills_the_process_tree() {
    for profile in [
        TerminationProfile::TerminateGroup,
        TerminationProfile::AwaitOwner,
        TerminationProfile::KillGroupAlways,
    ] {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("pid");
        let mut spec = shell(TREE, &path);
        spec.termination = profile;
        let task = tokio::spawn(SystemProcessRunner.run(spec, CancellationToken::new()));
        let descendant = KillOnDrop(read_pid(&path).await);
        task.abort();
        assert!(task.await.unwrap_err().is_cancelled());
        assert_stops(descendant.0).await;
    }
}

#[tokio::test]
async fn dropping_the_run_future_during_the_grace_period_kills_the_tree() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("pid");
    let spec = shell(STUBBORN_TREE, &path);
    let cancel = CancellationToken::new();
    let mut run = SystemProcessRunner.run(spec, cancel.clone());
    let descendant = tokio::select! {
        result = &mut run => panic!("fixture exited early: {result:?}"),
        pid = read_pid(&path) => KillOnDrop(pid),
    };
    cancel.cancel();
    // Poll long enough to send SIGTERM, but not to finish the 200ms grace.
    assert!(
        tokio::time::timeout(Duration::from_millis(50), &mut run)
            .await
            .is_err()
    );
    drop(run);
    assert_stops(descendant.0).await;
}

#[tokio::test]
async fn cancellation_still_kills_a_descendant_ignoring_sigterm() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("pid");
    let spec = shell(STUBBORN_TREE, &path);
    let cancel = CancellationToken::new();
    let task = tokio::spawn(SystemProcessRunner.run(spec, cancel.clone()));
    let descendant = KillOnDrop(read_pid(&path).await);
    cancel.cancel();
    assert!(matches!(task.await.unwrap(), Err(ProcrunError::Cancelled)));
    assert_stops(descendant.0).await;
}

#[tokio::test]
async fn completed_await_owner_run_leaves_descendants_to_their_owner() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("pid");
    let mut spec = shell("sleep 30 >/dev/null 2>&1 & echo $! > \"$1\"", &path);
    spec.termination = TerminationProfile::AwaitOwner;
    let result = SystemProcessRunner
        .run(spec, CancellationToken::new())
        .await;
    let descendant = KillOnDrop(read_pid(&path).await);
    assert!(result.is_ok(), "{result:?}");
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(test_kill_process(descendant.0), Ok(()));
}

type Lengths = Arc<Mutex<Vec<usize>>>;

fn record_lengths() -> (Lengths, noko_procrun::OutputCallback) {
    let lengths = Lengths::default();
    let seen = lengths.clone();
    (
        lengths,
        Arc::new(move |_, data: &[u8]| seen.lock().unwrap().push(data.len())),
    )
}

#[tokio::test]
async fn on_line_never_receives_an_unbounded_line() {
    let mut spec = shell(
        "head -c 3000000 /dev/zero; echo; echo tail",
        Path::new("unused"),
    );
    let (lengths, callback) = record_lengths();
    spec.on_line = Some(callback);
    let result = SystemProcessRunner
        .run(spec, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(result.stdout.len(), 3_000_006);
    assert_eq!(*lengths.lock().unwrap(), [MAX_LINE_BYTES, 5]);
}

#[tokio::test]
async fn on_chunk_never_receives_bytes_past_the_output_limit() {
    let mut spec = shell("head -c 4096 /dev/zero", Path::new("unused"));
    spec.output_limit = Some(100);
    let (lengths, callback) = record_lengths();
    spec.on_chunk = Some(callback);
    let result = SystemProcessRunner
        .run(spec, CancellationToken::new())
        .await
        .unwrap();
    assert!(result.truncated);
    let lengths = lengths.lock().unwrap();
    assert_eq!(lengths.iter().sum::<usize>(), 100, "{lengths:?}");
    assert!(!lengths.contains(&0));
}
