use chrono::{DateTime, Duration, Utc};
use noko_observe::*;
use noko_session::{SessionId, SessionSnapshot, SnapshotLoader, StoreError};
use serde_json::{Value, json};
use std::{collections::BTreeMap, sync::Arc};

fn now() -> DateTime<Utc> {
    DateTime::parse_from_rfc3339("2026-01-01T00:00:00Z")
        .unwrap()
        .with_timezone(&Utc)
}
fn id(value: &str) -> SessionId {
    SessionId::new(value).unwrap()
}
fn snapshot(name: &str, status: &str) -> SessionSnapshot {
    serde_json::from_value(json!({"sessionId":name,"rootSessionId":"a","parentSessionId":null,"workflowId":"wf","status":status,"failureKind":null,"currentStepId":"step","createdAt":now(),"updatedAt":now(),"executions":[],"messages":[],"variables":{},"recoveryLineage":null,"metadata":{}})).unwrap()
}
fn execution(name: &str, status: &str, backend: Option<&str>, metadata: Value) -> Value {
    json!({"executionId":name,"stepId":"step","nodeId":"node","attempt":1,"status":status,"failureKind":null,"failureReason":null,"inputSnapshot":{},"acceptedOutput":null,"outputDigest":null,"startedAt":now(),"completedAt":null,"tokens":0,"cost":0,"durationMs":0,"backend":backend,"metadata":metadata})
}
#[test]
fn digest_uses_persisted_data_and_execution_evidence() {
    let mut s = snapshot("a", "running");
    s.metadata = json!({"effectiveStepBudget":12,"stepBudget":{"limit":3},"gateVisitCounts":{"gate":4},"currentStage":"review","previousStatus":"created"});
    s.executions = vec![serde_json::from_value(execution("one", "completed", Some("old"), json!({"importedFrom":"earlier", "recentBackendEvents":[{"timestamp":"2026-01-01T00:00:01Z"}]}))).unwrap(), serde_json::from_value(execution("two", "running", Some("active"), json!({"gateId":"ignored"}))).unwrap()];
    let d = summarize_snapshot(&s, now());
    assert_eq!(d.new_execution_count, 1);
    assert_eq!(d.effective_step_budget, Some(12));
    assert_eq!(d.gate_visit_counts.get("gate"), Some(&4));
    assert_eq!(d.active_backend.as_deref(), Some("active"));
    assert_eq!(d.latest_backend_event_age_ms, Some(0));
    assert_eq!(d.current_stage.as_deref(), Some("review"));
    s.metadata = json!({});
    assert_eq!(
        summarize_snapshot(&s, now())
            .gate_visit_counts
            .get("ignored"),
        Some(&1)
    );
    for status in ["failed", "cancelled"] {
        s.executions[1] =
            serde_json::from_value(execution("two", status, None, json!({"gateId":"ignored"})))
                .unwrap();
        assert!(summarize_snapshot(&s, now()).gate_visit_counts.is_empty());
    }
}
#[derive(Default)]
struct Graph {
    nodes: BTreeMap<SessionId, SessionSnapshot>,
    edges: BTreeMap<SessionId, Vec<SessionId>>,
}
impl SnapshotLoader for Graph {
    fn load_snapshot(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        self.nodes.get(id).cloned().ok_or(StoreError::NotFound)
    }
    fn list_child_snapshots(&self, id: &SessionId) -> Result<Vec<SessionSnapshot>, StoreError> {
        self.edges
            .get(id)
            .into_iter()
            .flatten()
            .map(|child| self.load_snapshot(child))
            .collect()
    }
}
fn graph() -> Graph {
    let mut g = Graph::default();
    for name in ["a", "b", "c", "d"] {
        g.nodes.insert(id(name), snapshot(name, "completed"));
    }
    g.edges.insert(id("a"), vec![id("c"), id("b"), id("b")]);
    g.edges.insert(id("b"), vec![id("a"), id("d")]);
    g.edges.insert(id("c"), vec![id("d")]);
    g
}
#[test]
fn rollup_cuts_cycles_and_duplicates_and_sorts() {
    let g = graph();
    let view = rollup(&g, &id("a"), true, 10, now()).unwrap();
    assert_eq!(
        view.root
            .children
            .iter()
            .map(|n| n.digest.session_id.as_str())
            .collect::<Vec<_>>(),
        vec!["b", "c"]
    );
    assert_eq!(view.root.children[0].children.len(), 1);
    assert!(view.root.children[1].children.is_empty());
    assert_eq!(view.truncated, Some(false));
    assert!(is_terminal_node(&view.root));
    let mut g = g;
    g.nodes.get_mut(&id("d")).unwrap().status = noko_session::SessionStatus::Running;
    assert!(!is_terminal_node(
        &rollup(&g, &id("a"), true, 10, now()).unwrap().root
    ));
}
#[test]
fn rollup_honors_truncation_and_omits_unrequested_metadata() {
    let g = graph();
    let view = rollup(&g, &id("a"), true, 2, now()).unwrap();
    assert_eq!(view.truncated, Some(true));
    assert!(!is_terminal_node(&view.root));
    let view = rollup(&g, &id("a"), false, 1, now()).unwrap();
    assert_eq!(view.truncated, None);
    assert_eq!(view.snapshot_limit, None);
    assert!(!view.root.truncated_children);
    let json = serde_json::to_value(view).unwrap();
    assert!(json.get("truncated").is_none());
    assert!(json.get("snapshotLimit").is_none());
    assert!(matches!(
        rollup(&g, &id("a"), false, 0, now()),
        Err(ObserveError::InvalidLimit)
    ));
}
fn input(age: i64) -> ActivityInput {
    ActivityInput {
        now: now(),
        last_event_at: Some(now() - Duration::milliseconds(age)),
        requires_correlated_artifact: false,
        probe_evidence: None,
        thresholds: ActivityThresholds::default(),
    }
}
fn evidence(stale: Option<bool>, ambiguous: bool) -> ActivityEvidence {
    ActivityEvidence {
        observed_at: None,
        correlated_artifact_stale: stale,
        ambiguous_correlation: ambiguous,
        detail: None,
    }
}
#[test]
fn activity_boundaries_and_correlation() {
    for (age, verdict) in [
        (29_999, ActivityVerdict::Active),
        (30_000, ActivityVerdict::Active),
        (30_001, ActivityVerdict::Quiet),
        (179_999, ActivityVerdict::Quiet),
        (180_000, ActivityVerdict::StalledSuspect),
    ] {
        assert_eq!(classify_activity(&input(age)), verdict);
    }
    let mut i = input(180_000);
    i.requires_correlated_artifact = true;
    for (stale, result) in [
        (Some(true), ActivityVerdict::StalledSuspect),
        (Some(false), ActivityVerdict::Quiet),
        (None, ActivityVerdict::Unknown),
    ] {
        i.probe_evidence = Some(evidence(stale, false));
        assert_eq!(classify_activity(&i), result);
    }
    i.probe_evidence = Some(evidence(Some(true), true));
    assert_eq!(classify_activity(&i), ActivityVerdict::Unknown);
    assert_eq!(classify_activity(&input(-1)), ActivityVerdict::Unknown);
    i.last_event_at = None;
    i.probe_evidence = None;
    assert_eq!(classify_activity(&i), ActivityVerdict::Unknown);
}
struct TestProbe(&'static str);
impl Probe for TestProbe {
    fn backend(&self) -> &str {
        self.0
    }
    fn assess(&self, _: &ProbeInput) -> Result<ActivityEvidence, ProbeError> {
        Err(ProbeError("failed".into()))
    }
}
#[test]
fn probes_reject_duplicates_and_report_failures() {
    let mut r = ProbeRegistry::default();
    r.register(Arc::new(TestProbe("test"))).unwrap();
    assert!(matches!(
        r.register(Arc::new(TestProbe("test"))),
        Err(ObserveError::DuplicateProbe(_))
    ));
    assert!(matches!(
        r.register(Arc::new(TestProbe(""))),
        Err(ObserveError::DuplicateProbe(_))
    ));
    let i = ProbeInput {
        now: now(),
        session_id: id("a"),
    };
    assert!(matches!(
        r.assess("missing", &i),
        Err(ObserveError::MissingProbe(_))
    ));
    assert!(matches!(r.assess("test", &i), Err(ObserveError::Probe(_))));
}
