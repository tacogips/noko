use super::*;
use crate::composition::execution::{
    agent_resume,
    build::{self, LocalExecutionConfig},
    host,
    host_overrides::{AgentResume, HostOverrides},
    resolve::WorkflowRef,
};
use noko_registry::catalog::WorkflowScope;
use noko_sqlitex::turso::params;

#[test]
fn env_override_reaches_hosts() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let ctx = Composition::from_parts(
        Default::default(),
        Default::default(),
        root.clone(),
        root.clone(),
        root.clone(),
        root.clone(),
    );
    let overrides = HostOverrides {
        env: BTreeMap::from([("OVERRIDE_TEST".into(), "value".into())]),
        ..Default::default()
    };
    let overlaid = build::overlay_composition(&ctx, &overrides);
    let route = host::agent_route_host(
        &overlaid,
        root,
        Arc::new(noko_clock::SystemClock),
        None,
        None,
    );
    assert_eq!(
        route.env.get("OVERRIDE_TEST").map(String::as_str),
        Some("value")
    );
}
#[tokio::test]
async fn agent_resume_requires_owned_session_and_matching_node() {
    let temp = tempfile::tempdir().unwrap();
    let (execution, _) = setup(
        temp.path(),
        json!({"id":"fixture", "nodes":[{"id":"start","kind":"agent"}]}),
    );
    let launched = execution
        .launch(input(), LaunchControls::default())
        .await
        .unwrap();
    let snapshot = execution
        .snapshot(&noko_session::SessionId::new(&launched.session_id).unwrap())
        .unwrap()
        .unwrap();
    let source = snapshot.executions.first().unwrap().execution_id.clone();
    let session = snapshot.session_id.clone();
    let definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({"id":"fixture", "nodes":[{"id":"start","kind":"agent"}]}))
            .unwrap(),
    )
    .unwrap();
    let other = WorkflowDefinition::materialize(
        serde_json::from_value(json!({"id":"other", "nodes":[{"id":"other","kind":"agent"}]}))
            .unwrap(),
    )
    .unwrap();
    let request = AgentResume {
        session: Some(launched.session_id.clone()),
        execution: Some(source.to_string()),
        ..Default::default()
    };
    assert_eq!(
        agent_resume::resolve(&execution.store, &request, &other).unwrap_err(),
        "source execution node does not match"
    );
    assert_eq!(
        agent_resume::resolve(&execution.store, &request, &definition).unwrap_err(),
        "backend session receipt not found"
    );
    let append = |receipt: &str| {
        execution
            .store
            .store
            .transaction(|tx| {
                noko_store_sqlite::backend_events::append_backend_event_in(
                    tx, &session, &source, receipt, 10,
                )?;
                Ok(())
            })
            .unwrap();
    };
    // A live follow-up identity alone is not a resumable conversation.
    append(r#"{"kind":"agent","backendSessionId":"1:8:thread-1turn-1"}"#);
    assert_eq!(
        agent_resume::resolve(&execution.store, &request, &definition).unwrap_err(),
        "backend session receipt not found"
    );
    append(r#"{"kind":"vendor_session","backendSessionId":"vendor-session"}"#);
    let (node, backend) = agent_resume::resolve(&execution.store, &request, &definition).unwrap();
    assert_eq!(node.as_str(), "start");
    assert_eq!(backend, "vendor-session");
    // A later live receipt does not displace the vendor conversation.
    append(r#"{"kind":"agent","backendSessionId":"2:8:thread-1turn-2"}"#);
    let (_, backend) = agent_resume::resolve(&execution.store, &request, &definition).unwrap();
    assert_eq!(backend, "vendor-session");
    // Each strict scenario response is consumed by the first launch. Build a
    // fresh driver against the same store for the independent second session.
    let (second_execution, _) = setup(
        temp.path(),
        json!({"id":"fixture", "nodes":[{"id":"start","kind":"agent"}]}),
    );
    let second = second_execution
        .launch(input(), LaunchControls::default())
        .await
        .unwrap();
    let wrong_session = AgentResume {
        session: Some(second.session_id),
        execution: Some(source.to_string()),
        ..Default::default()
    };
    assert_eq!(
        agent_resume::resolve(&execution.store, &wrong_session, &definition).unwrap_err(),
        "source execution not found"
    );
    execution.store.store.transaction(|tx| {
        tx.connection().execute("UPDATE workflow_execution_owners SET owner='foreign-owner' WHERE session_id=?1", params![session.as_str()]).map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
        Ok(())
    }).unwrap();
    assert_eq!(
        agent_resume::resolve(&execution.store, &request, &definition).unwrap_err(),
        "source session not found"
    );
}
#[tokio::test]
async fn agent_resume_rejected_with_mock_scenario() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let env = crate::composition::execution::resolve::test_support::isolated_config_env(&root, "");
    let ctx = Composition::from_parts(
        Default::default(),
        env,
        root.clone(),
        root.clone(),
        root.join("app"),
        root.clone(),
    );
    let scenario = root.join("scenario.json");
    std::fs::write(
        &scenario,
        r#"{"mode":"strict","nodes":{"one":[{"output":{}}],"two":[{"output":{}}]}}"#,
    )
    .unwrap();
    let workflow =
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/run/simple");
    let seed_store = LocalSessionStore::open(&ctx).unwrap();
    let wf_id = crate::composition::execution::resolve::test_support::register_bundle(
        &seed_store,
        &workflow,
    );
    let config = || LocalExecutionConfig {
        sandbox_policy: None,
        working_dir: root.clone(),
        store: LocalSessionStore::open(&ctx).unwrap(),
        artifact_root: root.clone(),
        scenario: Some(scenario.clone()),
        workflow_ref: WorkflowRef::Registered(wf_id.clone()),
        scope: WorkflowScope::Auto,
    };
    build::build_with_overrides(&ctx, config(), &HostOverrides::default())
        .await
        .expect("workflow and scenario are valid");
    let overrides = HostOverrides {
        agent_resume: Some(AgentResume::default()),
        ..Default::default()
    };
    match build::build_with_overrides(&ctx, config(), &overrides).await {
        Err(build::BuildError::Rejected(rejection)) => {
            assert_eq!(rejection.code, "INVALID_EXECUTION");
            assert_eq!(
                rejection.message,
                "agent resume cannot be used with a mock scenario"
            );
        }
        Err(other) => panic!("unexpected build error: {other:?}"),
        Ok(_) => panic!("resume with a mock scenario was accepted"),
    }
}

#[tokio::test]
async fn acknowledging_an_interruption_cannot_be_combined_with_retry_or_a_step_budget() {
    use crate::composition::execution::provider::LocalResumeOverrides;
    use noko_graphql::execution::ResumeSessionInput;
    let temp = tempfile::tempdir().unwrap();
    let (execution, _) = setup(
        temp.path(),
        json!({"id":"fixture", "nodes":[{"id":"start","kind":"agent"}]}),
    );
    let combinations = [
        LocalResumeOverrides {
            retry_failed_step: true,
            acknowledge_interrupted: vec!["attempt".into()],
            ..Default::default()
        },
        LocalResumeOverrides {
            max_steps: Some(5),
            acknowledge_interrupted: vec!["attempt".into()],
            ..Default::default()
        },
    ];
    for overrides in combinations {
        let rejection = execution
            .resume_with_overrides(
                ResumeSessionInput {
                    workflow_id: "fixture".into(),
                    session_id: "any-session".into(),
                    manager_session_id: None,
                },
                overrides,
                LaunchControls::default(),
            )
            .await
            .err()
            .expect("the combination must be refused before any session is read");
        assert_eq!(rejection.code, "UNSUPPORTED_OVERRIDE");
        assert!(
            rejection
                .message
                .contains("acknowledging an interrupted execution cannot be combined"),
            "{}",
            rejection.message
        );
    }
}
