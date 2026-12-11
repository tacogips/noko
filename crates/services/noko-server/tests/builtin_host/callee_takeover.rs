//! A successor or a human full rerun whose callee graph no longer admits.
use super::*;
use async_graphql::{EmptySubscription, Request, Schema, Variables};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use noko_graphql::{
    handover::{HandoverMutation, HandoverQuery, HostTaskHandoverProvider},
    registry::RegistryPrincipal,
};
use noko_server::work_execution::{HumanFullRerunAuthority, work_channel_for_host};
use noko_work::records::{Decision, DecisionKind, DecisionProducer};

pub(super) struct Human;
impl HumanFullRerunAuthority for Human {
    fn permits(&self, owner: &str, _: &Decision) -> bool {
        owner == "owner"
    }
}

pub(super) fn full_rerun(now: InstantUtc) -> Decision {
    Decision {
        id: DecisionId::new("decision").unwrap(),
        task_id: TaskId::new("task").unwrap(),
        attempt_id: Some(AttemptId::new("earlier").unwrap()),
        producer: DecisionProducer::Human,
        kind: DecisionKind::Rerun { from_step_id: None },
        reason: "retry".into(),
        caused_by: vec![],
        created_at: now,
    }
}

#[tokio::test]
async fn a_human_full_rerun_with_a_failing_callee_graph_writes_nothing() {
    let invalid = grand(json!({"id":"g","nodeId":"a","transitions":[{"toStepId":"ghost"}]}));
    let refused = offer(calling_child("g"), Some(invalid), &[], true, true);
    assert!(matches!(
        refused.started,
        Err(WorkAdmissionError::Callees(_))
    ));
    assert_nothing_admitted(&refused, "external callee admission failed");
    let unbound = offer(leaf_child(), None, &[], false, true);
    assert_nothing_admitted(&unbound, "callee preflight is not available");
}

fn number(store: &SqliteStore, query: &str) -> i64 {
    store
        .transaction(|tx| {
            Ok(tx
                .connection()
                .query_row(query, [], |row| row.get(0))
                .unwrap())
        })
        .unwrap()
}

async fn mutate(
    schema: &Schema<HandoverQuery, HandoverMutation, EmptySubscription>,
    request: Request,
    field: &str,
) -> Value {
    let actor = RegistryPrincipal {
        id: "actor".into(),
        locally_trusted: false,
        authoring: false,
    };
    let response = schema.execute(request.data(actor)).await;
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    let mut data = response.data.into_json().unwrap();
    let payload = data[field].take();
    assert_eq!(payload["errors"], json!([]), "{field}: {payload}");
    payload
}

/// Reserve a successor and give it to the launcher of `host`.
async fn reserve(
    schema: &Schema<HandoverQuery, HandoverMutation, EmptySubscription>,
    handover: &str,
) -> ClaimedWorkAttempt {
    let request = Request::new(format!(
        "mutation {{ takeoverTask(input:{{taskId:\"task\",handoverId:\"{handover}\",hostId:\"host\",traits:[]}}) {{ attemptId sessionId fence heartbeatToken errors {{ code }} }} }}"
    ));
    let successor = mutate(schema, request, "takeoverTask").await;
    let text = |key: &str| successor[key].as_str().unwrap().to_owned();
    ClaimedWorkAttempt {
        workflow_name: "parent".into(),
        binding: HandoverRuntimeBinding {
            task_id: "task".into(),
            attempt_id: text("attemptId"),
            session_id: text("sessionId"),
            fence: successor["fence"].as_u64().unwrap(),
            host_id: "host".into(),
        },
        owner: "owner".into(),
        generation: "successor-generation".into(),
        credential: zeroize::Zeroizing::new(
            URL_SAFE_NO_PAD.decode(text("heartbeatToken")).unwrap(),
        ),
    }
}

#[tokio::test]
async fn a_takeover_refused_by_the_callee_graph_releases_its_successor() {
    let run = run_call(asking_child()).await;
    let outcome = run.outcome.unwrap();
    assert_eq!(outcome.status, SessionStatus::Suspended, "{outcome:?}");
    let root = run.temp.path().canonicalize().unwrap();
    let host = Arc::new(
        RuntimeHandoverHost::new(
            vec![HandoverPrincipalPolicy {
                principal_id: "actor".into(),
                tasks: ["task".to_owned()].into_iter().collect(),
                placement: HandoverPlacement {
                    host_id: "host".into(),
                    traits: vec![],
                    backend: None,
                    model: None,
                },
            }],
            NonZeroUsize::new(2).unwrap(),
            NonZeroUsize::new(1_000_000).unwrap(),
        )
        .unwrap(),
    );
    let provider = Arc::new(HostTaskHandoverProvider::new(
        root.clone(),
        run.store.clone(),
        host,
        run.clock.clone(),
        NonZeroUsize::new(2).unwrap(),
    ));
    let schema = Schema::build(
        HandoverQuery(provider.clone()),
        HandoverMutation(provider),
        EmptySubscription,
    )
    .finish();
    let report = Request::new("mutation($input:ReportAttemptInput!) { reportAttempt(input:$input) { handoverId errors { code } } }")
        .variables(Variables::from_json(json!({"input":{"attemptId":"attempt","token":URL_SAFE_NO_PAD.encode([2;32]),"snapshot":outcome,"deliverables":[]}})));
    let report = mutate(&schema, report, "reportAttempt").await;
    let handover = report["handoverId"].as_str().unwrap().to_owned();
    let answer = Request::new(
        "mutation { answerTask(input:{taskId:\"task\",questionId:\"approval\",answer:{}}) { errors { code } } }",
    );
    mutate(&schema, answer, "answerTask").await;

    let now = {
        use noko_clock::Clock;
        run.clock.now()
    };
    let leases = number(
        &run.store,
        "SELECT COUNT(*) FROM work_leases WHERE state='active'",
    );
    let sessions = number(&run.store, "SELECT COUNT(*) FROM workflow_execution_owners");
    let task = || -> String {
        run.store
            .transaction(|tx| {
                Ok(tx
                    .connection()
                    .query_row("SELECT state FROM work_tasks", [], |row| row.get(0))
                    .unwrap())
            })
            .unwrap()
    };
    let before = task();
    let channel = || {
        work_channel_for_host(
            run.store.clone(),
            NonZeroUsize::new(2).unwrap(),
            "host".into(),
        )
    };
    let child = root.join("workflows/child/workflow.json");
    let authored = std::fs::read(&child).unwrap();

    // An unbound launcher knows from the predecessor's evidence that the graph
    // calls out, and refuses; a bound one refuses the broken callee.
    for (bound, reason) in [
        (false, "callee preflight is not available"),
        (true, "external callee admission failed"),
    ] {
        let successor = reserve(&schema, &handover).await;
        let (launcher, _ingress) = channel();
        if bound {
            let mut broken: Value = serde_json::from_slice(&authored).unwrap();
            broken["steps"][1]["transitions"] = json!([{"toStepId":"ghost"}]);
            std::fs::write(&child, broken.to_string()).unwrap();
            launcher.bind_callee_preflight(run.factory.clone());
        }
        let refused = launcher
            .takeover(successor, now)
            .map(drop)
            .expect_err("the successor is refused");
        assert!(
            matches!(refused, WorkAdmissionError::Callees(_)),
            "{refused}"
        );
        assert!(refused.to_string().contains(reason), "{refused}");
        assert_eq!(
            number(
                &run.store,
                "SELECT COUNT(*) FROM work_leases WHERE state='active'"
            ),
            leases
        );
        assert_eq!(
            number(&run.store, "SELECT COUNT(*) FROM workflow_execution_owners"),
            sessions
        );
        assert_eq!(task(), before);
    }

    // The released handover can be taken over once the graph is repaired.
    std::fs::write(&child, &authored).unwrap();
    let successor = reserve(&schema, &handover).await;
    let (launcher, _ingress) = channel();
    launcher.bind_callee_preflight(run.factory.clone());
    launcher
        .takeover(successor, now)
        .map(drop)
        .expect("a sound graph is queued");
}
