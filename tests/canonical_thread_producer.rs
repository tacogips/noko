use std::sync::Arc;

use noko_orchestrator::{
    db,
    knowledge_bot::{ResearchThreadStore, TurnRole},
};
use noko_redact::Redactor;
use noko_tui::{
    delegator::{Delegator, HarnessId, HarnessTransport, SandboxCaps},
    views::drone_inspector::RedactedText,
};

#[derive(Default)]
struct Capture(String);

impl HarnessTransport for Capture {
    type Error = ();
    async fn reuse(&mut self, _: HarnessId, _: u64, _: SandboxCaps) -> Result<(), ()> {
        Ok(())
    }
    async fn resume(
        &mut self,
        _: HarnessId,
        _: u64,
        _: &[(u64, RedactedText)],
        _: SandboxCaps,
    ) -> Result<(), ()> {
        Ok(())
    }
    async fn fresh(
        &mut self,
        _: HarnessId,
        _: u64,
        summary: &RedactedText,
        _: SandboxCaps,
    ) -> Result<(), ()> {
        self.0 = summary.as_str().to_owned();
        Ok(())
    }
}

#[tokio::test]
async fn host_thread_producer_reads_stored_turns_and_keeps_drone_output_opaque() {
    let temp_root = std::env::temp_dir().canonicalize().unwrap();
    let dir = tempfile::Builder::new()
        .prefix("nk-")
        .tempdir_in(temp_root)
        .unwrap();
    let clock = Arc::new(noko_clock::SystemClock);
    let db = db::open(
        &dir.path().join("private").join("orchestrator.sqlite"),
        clock.as_ref(),
    )
    .unwrap();
    let mut redactor = Redactor::new();
    redactor.register_secret("synthetic-secret");
    let store = ResearchThreadStore::new(db, clock, redactor.clone()).unwrap();
    let thread = store.create(&"topic:example".parse().unwrap()).unwrap();
    store
        .append(thread, TurnRole::User, "hello synthetic-secret", &[], None)
        .unwrap();
    let drone = "00000000-0000-7000-8000-000000000001".parse().unwrap();
    let output = "00000000-0000-0000-0000-000000000042";
    store
        .append(thread, TurnRole::DroneRef, output, &[], Some(drone))
        .unwrap();
    let caps = SandboxCaps::default();
    let canonical = noko_app_core::canonical_thread::CanonicalThread::read(&store, thread).unwrap();
    let mut delegator =
        Delegator::from_host_thread(&canonical, HarnessId::Codex, 1, caps, caps, &redactor)
            .unwrap();
    let mut capture = Capture::default();
    delegator
        .switch(HarnessId::Gemini, caps, &redactor, &mut capture)
        .await
        .unwrap();
    assert!(capture.0.contains("hello [REDACTED]"));
    assert!(capture.0.contains(output));
    assert!(!capture.0.contains("synthetic-secret"));
}

#[test]
fn host_thread_producer_rejects_drone_text_disguised_as_bot_output() {
    let temp_root = std::env::temp_dir().canonicalize().unwrap();
    let dir = tempfile::Builder::new()
        .prefix("nk-")
        .tempdir_in(temp_root)
        .unwrap();
    let clock = Arc::new(noko_clock::SystemClock);
    let db = db::open(
        &dir.path().join("private").join("orchestrator.sqlite"),
        clock.as_ref(),
    )
    .unwrap();
    let store = ResearchThreadStore::new(db, clock, Redactor::new()).unwrap();
    let thread = store.create(&"topic:example".parse().unwrap()).unwrap();
    let drone = "00000000-0000-7000-8000-000000000001".parse().unwrap();
    store
        .append(thread, TurnRole::Bot, "raw drone output", &[], Some(drone))
        .unwrap();

    assert!(matches!(
        noko_app_core::canonical_thread::CanonicalThread::read(&store, thread),
        Err(noko_app_core::canonical_thread::HostThreadError::InvalidTurn)
    ));
    assert!(
        store
            .append(
                thread,
                TurnRole::DroneRef,
                "raw drone output",
                &[],
                Some(drone)
            )
            .is_err()
    );
}
