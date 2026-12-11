use super::*;

#[test]
fn native_session_state_is_reused_and_released_at_terminal() {
    let base = tempfile::tempdir().unwrap();
    let lifecycle = Arc::new(NativeLifecycle::default());
    lifecycle.enable_execution_state(base.path().canonicalize().unwrap().join("native-state"));
    let session = SessionId::new("session-1").unwrap();
    let first = ExecutionId::new("execution-1").unwrap();
    let next = ExecutionId::new("execution-2").unwrap();
    let path = lifecycle
        .execution_state(&session, &first)
        .unwrap()
        .unwrap();
    assert!(path.join("owner.json").is_file());
    assert_eq!(
        lifecycle.execution_state(&session, &next).unwrap(),
        Some(path.clone())
    );
    lifecycle.complete_session(&session);
    assert!(!path.exists());
}

#[test]
fn native_state_lease_removes_terminal_state() {
    for _ in ["completed", "failed", "cancelled"] {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().to_owned();
        let lifecycle = Arc::new(NativeLifecycle::default());
        let mut lease = NativeStateLease::new(ExecutionId::new("exec-1").unwrap(), lifecycle, dir);
        lease.mark_terminal();
        drop(lease);
        assert!(!path.exists());
    }
}

#[test]
fn native_state_lease_retains_suspended_state_until_terminal() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().to_owned();
    let lifecycle = Arc::new(NativeLifecycle::default());
    let execution = ExecutionId::new("exec-1").unwrap();
    drop(NativeStateLease::new(
        execution.clone(),
        lifecycle.clone(),
        dir,
    ));
    assert!(path.exists());
    lifecycle.complete_execution(&execution);
    assert!(!path.exists());
}

#[test]
fn native_state_lease_retains_fenced_or_busy_state() {
    for fenced in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().to_owned();
        let lifecycle = Arc::new(NativeLifecycle::default());
        {
            let mut state = lifecycle.state.lock().unwrap();
            state.busy = !fenced;
            state.fenced = fenced;
        }
        let mut lease =
            NativeStateLease::new(ExecutionId::new("exec-1").unwrap(), lifecycle.clone(), dir);
        lease.mark_terminal();
        drop(lease);
        assert!(path.exists());
        // Avoid changing the process-wide fail-stop state in this unit test.
        let mut state = lifecycle.state.lock().unwrap();
        state.busy = false;
        state.fenced = false;
        state.resources_guard.clear();
        drop(state);
        assert!(!path.exists());
    }
}
