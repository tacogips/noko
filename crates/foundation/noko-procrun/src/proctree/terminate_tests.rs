use super::*;
use std::path::Path;
use tokio::process::Command;

/// Kills the fixture's group if a test fails before stopping it.
struct Group(Pid);
impl Drop for Group {
    fn drop(&mut self) {
        signal(self.0, true, Signal::KILL);
    }
}

/// Start `script` as the leader of its own group and wait until it creates `$1`.
async fn start(script: &str, ready: &Path, other: &Path) -> (Child, Group) {
    let child = Command::new("/bin/sh")
        .args(["-c", script, "sh"])
        .arg(ready)
        .arg(other)
        .process_group(0)
        .spawn()
        .unwrap();
    let group = Group(Pid::from_raw(child.id().unwrap() as i32).unwrap());
    timeout_at(Instant::now() + Duration::from_secs(10), async {
        while !ready.exists() {
            sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("fixture did not become ready");
    (child, group)
}

#[test]
fn init_is_never_a_signal_target() {
    assert!(!signalable(Pid::from_raw(1).unwrap()));
    assert!(signalable(Pid::from_raw(2).unwrap()));
}

#[tokio::test]
async fn returns_as_soon_as_the_whole_group_has_stopped() {
    let dir = tempfile::tempdir().unwrap();
    for profile in [
        TerminationProfile::TerminateGroup,
        TerminationProfile::AwaitOwner,
    ] {
        let ready = dir.path().join(format!("{profile:?}"));
        let (mut child, group) = start(": > \"$1\"; exec sleep 30", &ready, &ready).await;
        let began = Instant::now();
        terminate(&mut child, group.0, profile, Duration::from_secs(20)).await;
        assert!(began.elapsed() < Duration::from_secs(10), "{profile:?}");
        child.wait().await.unwrap();
        barrier(group.0).await.unwrap();
    }
}

#[tokio::test]
async fn descendant_ignoring_sigterm_gets_the_grace_and_is_then_killed() {
    let dir = tempfile::tempdir().unwrap();
    let ready = dir.path().join("ready");
    // The leader dies on SIGTERM; its background child ignores it.
    let script = "(trap '' TERM; : > \"$1\"; exec sleep 30) & wait";
    let (mut child, group) = start(script, &ready, &ready).await;
    let grace = Duration::from_millis(500);
    let began = Instant::now();
    terminate(
        &mut child,
        group.0,
        TerminationProfile::TerminateGroup,
        grace,
    )
    .await;
    assert!(began.elapsed() >= grace);
    child.wait().await.unwrap();
    barrier(group.0).await.unwrap();
}

#[tokio::test]
async fn descendant_may_finish_its_cleanup_after_the_leader_exits() {
    let dir = tempfile::tempdir().unwrap();
    let ready = dir.path().join("ready");
    let cleaned = dir.path().join("cleaned");
    let script = "(trap 'sleep 0.3; : > \"$2\"; exit 0' TERM; : > \"$1\"; \
                  while :; do sleep 0.05; done) & wait";
    let (mut child, group) = start(script, &ready, &cleaned).await;
    let began = Instant::now();
    terminate(
        &mut child,
        group.0,
        TerminationProfile::TerminateGroup,
        Duration::from_secs(20),
    )
    .await;
    assert!(cleaned.exists(), "descendant was not given its grace");
    assert!(began.elapsed() < Duration::from_secs(10));
    child.wait().await.unwrap();
    barrier(group.0).await.unwrap();
}
