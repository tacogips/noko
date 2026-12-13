use super::*;

#[derive(Default)]
struct Mock {
    calls: Vec<(HarnessId, u64, Vec<String>)>,
    fail: bool,
}
impl HarnessTransport for Mock {
    type Error = ();
    async fn reuse(&mut self, h: HarnessId, id: u64, _: SandboxCaps) -> Result<(), ()> {
        self.record(h, id, vec![])
    }
    async fn resume(
        &mut self,
        h: HarnessId,
        id: u64,
        delta: &[(u64, RedactedText)],
        _: SandboxCaps,
    ) -> Result<(), ()> {
        self.record(
            h,
            id,
            delta
                .iter()
                .map(|(i, s)| format!("{i}:{}", s.as_str()))
                .collect(),
        )
    }
    async fn fresh(
        &mut self,
        h: HarnessId,
        id: u64,
        summary: &RedactedText,
        _: SandboxCaps,
    ) -> Result<(), ()> {
        self.record(h, id, vec![summary.as_str().into()])
    }
}
impl Mock {
    fn record(&mut self, h: HarnessId, id: u64, data: Vec<String>) -> Result<(), ()> {
        if self.fail {
            return Err(());
        }
        self.calls.push((h, id, data));
        Ok(())
    }
}
fn caps() -> SandboxCaps {
    SandboxCaps {
        workspace_write: true,
        network: true,
        mutating_plugins: true,
    }
}
#[tokio::test]
async fn seven_mock_harnesses_reuse_exact_delta_and_expire() {
    let mut redactor = Redactor::new();
    redactor.register_secret("synthetic-secret");
    let mut d = Delegator::new(HarnessId::Codex, 1, caps(), caps());
    let mut mock = Mock::default();
    for h in [
        HarnessId::ClaudeCode,
        HarnessId::Codex,
        HarnessId::Gemini,
        HarnessId::Cursor,
        HarnessId::OpenCode,
        HarnessId::Kiro,
        HarnessId::Muse,
    ] {
        d.switch(h, caps(), &redactor, &mut mock).await.unwrap();

        d.begin_turn().unwrap();
        d.finish_turn(
            CanonicalTurn::Text(CanonicalText::from_host("turn synthetic-secret")),
            &redactor,
        )
        .unwrap();
    }
    let id = d.binding(HarnessId::ClaudeCode).unwrap().acp_session_id;
    assert_eq!(
        d.switch(HarnessId::ClaudeCode, caps(), &redactor, &mut mock)
            .await
            .unwrap(),
        HarnessHandoffPlan::ResumeNativeDelta {
            acp_session_id: id,
            from_turn_exclusive: 1,
            to_turn_inclusive: 7
        }
    );
    assert_eq!(
        mock.calls.last().unwrap().2,
        [
            "2:turn [REDACTED]",
            "3:turn [REDACTED]",
            "4:turn [REDACTED]",
            "5:turn [REDACTED]",
            "6:turn [REDACTED]",
            "7:turn [REDACTED]"
        ]
    );
    assert_eq!(
        d.switch(HarnessId::ClaudeCode, caps(), &redactor, &mut mock)
            .await
            .unwrap(),
        HarnessHandoffPlan::ReuseAlreadySynced { acp_session_id: id }
    );
    assert!(mock.calls.last().unwrap().2.is_empty());
    d.expire(HarnessId::ClaudeCode);
    let plan = d
        .switch(HarnessId::ClaudeCode, caps(), &redactor, &mut mock)
        .await
        .unwrap();
    assert!(matches!(
        plan,
        HarnessHandoffPlan::FreshSessionWithSummary {
            new_session_id: 8,
            ..
        }
    ));
}
#[tokio::test]
async fn fencing_failures_and_monotonic_caps() {
    let redactor = Redactor::new();
    let mut d = Delegator::new(HarnessId::Codex, 1, caps(), caps());
    let mut m = Mock::default();
    d.begin_turn().unwrap();
    assert_eq!(
        d.switch(HarnessId::Muse, caps(), &redactor, &mut m).await,
        Err(HandoffError::TurnInFlight)
    );
    d.finish_turn(
        CanonicalTurn::Text(CanonicalText::from_host("hello")),
        &redactor,
    )
    .unwrap();
    m.fail = true;
    assert_eq!(
        d.switch(HarnessId::Gemini, caps(), &redactor, &mut m).await,
        Err(HandoffError::Transport(()))
    );
    assert_eq!(d.active(), HarnessId::Codex);
    assert!(d.binding(HarnessId::Gemini).is_none());
    m.fail = false;
    let restricted = SandboxCaps {
        network: false,
        ..caps()
    };
    d.switch(HarnessId::Muse, restricted, &redactor, &mut m)
        .await
        .unwrap();
    assert_eq!(d.effective_caps(), restricted);
    d.switch(HarnessId::Cursor, caps(), &redactor, &mut m)
        .await
        .unwrap();
    assert_eq!(d.effective_caps(), caps());
    let host = SandboxCaps {
        network: false,
        ..caps()
    };
    let topic = SandboxCaps {
        workspace_write: false,
        ..caps()
    };
    let mut limited = Delegator::new(HarnessId::Codex, 1, host, topic);
    limited
        .switch(HarnessId::Gemini, caps(), &redactor, &mut m)
        .await
        .unwrap();
    assert_eq!(limited.effective_caps(), host.intersect(topic));
}
#[tokio::test]
async fn unsafe_redaction_and_drone_references_are_isolated() {
    let mut redactor = Redactor::new();
    redactor.register_exact_secret("REDACTED");
    let mut d = Delegator::new(HarnessId::Codex, 1, caps(), caps());
    let mut m = Mock::default();
    d.begin_turn().unwrap();
    assert_eq!(
        d.finish_turn(
            CanonicalTurn::Text(CanonicalText::from_host("REDACTED")),
            &redactor
        ),
        Err(HandoffError::RedactionFailed)
    );
    assert_eq!(d.current_turn(), 0);
    let redactor = Redactor::new();
    d.finish_turn(
        CanonicalTurn::DroneOutputRef("00000000-0000-0000-0000-000000000042".parse().unwrap()),
        &redactor,
    )
    .unwrap();
    d.switch(HarnessId::Gemini, caps(), &redactor, &mut m)
        .await
        .unwrap();
    assert_eq!(
        m.calls.last().unwrap().2,
        ["[drone output reference 00000000-0000-0000-0000-000000000042]"]
    );
}

#[tokio::test]
async fn aborted_turn_releases_fence_without_advancing() {
    let redactor = Redactor::new();
    let mut d = Delegator::new(HarnessId::Codex, 1, caps(), caps());
    let mut m = Mock::default();
    assert_eq!(d.abort_turn(), Err(HandoffError::NoTurnInFlight));
    d.begin_turn().unwrap();
    d.abort_turn().unwrap();
    assert_eq!(d.current_turn(), 0);
    d.switch(HarnessId::Gemini, caps(), &redactor, &mut m)
        .await
        .unwrap();
    d.begin_turn().unwrap();
}

#[tokio::test]
async fn late_registered_secrets_are_scrubbed_in_delta_and_recent_summary() {
    let mut redactor = Redactor::new();
    let mut d = Delegator::new(HarnessId::Codex, 1, caps(), caps());
    let mut m = Mock::default();
    d.switch(HarnessId::Gemini, caps(), &redactor, &mut m)
        .await
        .unwrap();
    d.begin_turn().unwrap();
    d.finish_turn(
        CanonicalTurn::Text(CanonicalText::from_host(&"old ".repeat(1200))),
        &redactor,
    )
    .unwrap();
    d.begin_turn().unwrap();
    d.finish_turn(
        CanonicalTurn::Text(CanonicalText::from_host("recent synthetic-late-secret")),
        &redactor,
    )
    .unwrap();
    redactor.register_secret("synthetic-late-secret");
    d.switch(HarnessId::Gemini, caps(), &redactor, &mut m)
        .await
        .unwrap();
    assert!(
        m.calls
            .last()
            .unwrap()
            .2
            .iter()
            .all(|s| !s.contains("synthetic-late-secret"))
    );
    d.expire(HarnessId::Gemini);
    d.switch(HarnessId::Gemini, caps(), &redactor, &mut m)
        .await
        .unwrap();
    let summary = &m.calls.last().unwrap().2[0];
    assert!(summary.starts_with("[earlier context omitted]\n"));
    assert!(summary.ends_with("recent [REDACTED]"));
    assert!(summary.chars().count() <= 4096);
}

#[tokio::test]
async fn late_secret_crossing_summary_cut_is_not_partially_disclosed() {
    let mut redactor = Redactor::new();
    let mut d = Delegator::new(HarnessId::Codex, 1, caps(), caps());
    let mut m = Mock::default();
    let secret = "synthetic-boundary-secret";
    let text = format!("{}{secret}{}", "a".repeat(100), "z".repeat(4060));
    d.begin_turn().unwrap();
    d.finish_turn(
        CanonicalTurn::Text(CanonicalText::from_host(&text)),
        &redactor,
    )
    .unwrap();
    redactor.register_secret(secret);
    d.switch(HarnessId::Gemini, caps(), &redactor, &mut m)
        .await
        .unwrap();
    let summary = &m.calls.last().unwrap().2[0];
    assert!(summary.starts_with("[earlier context omitted]\n"));
    assert!(!summary.contains(secret));
    assert!(!summary.contains("boundary-secret"));
    assert!(summary.ends_with(&"z".repeat(4060)));
}
