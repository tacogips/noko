use async_graphql::{EmptyMutation, EmptySubscription, Request, Schema};
use noko_graphql::{
    Scope,
    console::{
        ConsolePrincipal, ConsoleProvider, ConsoleQuery, HostOverviewData, InstanceDefinition,
        OpsOverviewRun, OpsOverviewWorkflow,
    },
};
use noko_server::{
    console::{ConsoleHost, HostConsoleSnapshot, HostInstanceMetadata, SourceKind},
    serving_admission::{Control, ControllerError, ServingController},
};
use std::{collections::BTreeMap, sync::Arc};

fn definition(id: &str) -> InstanceDefinition {
    serde_json::from_value(serde_json::json!({"identity":id,"workflowId":"workflow", "sourceIdentity":"source-1", "displayName":"One", "configuration":{"workingDirectory":"/private/path","environmentVariables":{"TOKEN":"secret-value"},"environmentResolution":{"required":["TOKEN","OTHER"]}}})).unwrap()
}
fn snapshot(revision: i32, controller: ServingController) -> HostConsoleSnapshot {
    controller.bind_instance("one").unwrap();
    HostConsoleSnapshot {
        profile: "local".into(),
        revision,
        instances: vec![definition("one")],
        controllers: BTreeMap::from([("one".into(), controller)]),
        metadata: BTreeMap::from([(
            "one".into(),
            HostInstanceMetadata {
                source_kind: SourceKind::Directory,
                is_default: false,
                enabled_at_launch: true,
            },
        )]),
        overview: Some(Arc::new(|| {
            Ok(HostOverviewData {
                workflows: vec![OpsOverviewWorkflow {
                    source_id: "source-1".into(),
                    name: "Workflow".into(),
                    workflow_id: "workflow".into(),
                    scope: "local".into(),
                    source_kind: "directory".into(),
                    entry_step_id: "start".into(),
                    manager_step_id: None,
                    steps: vec![],
                    nodes: vec![],
                    steps_truncated: false,
                }],
                workflows_truncated: false,
                runs: vec![OpsOverviewRun {
                    instance_id: "one".into(),
                    session_id: "session-1".into(),
                    workflow_id: "workflow".into(),
                    status: "running".into(),
                    current_step_id: Some("start".into()),
                    active_step_ids: vec!["start".into()],
                    updated_at: "2026-12-01T00:00:00Z".into(),
                }],
                runs_truncated: false,
            })
        })),
    }
}
#[tokio::test]
async fn publication_validation_and_real_generation() {
    let host = ConsoleHost::default();
    assert!(host.instances().await.is_err());
    let controller = ServingController::default();
    assert!(controller.bind_instance("other").is_ok());
    assert!(controller.bind_instance("one").is_err());
    let controller = ServingController::default();
    let mut duplicate = snapshot(1, controller.clone());
    duplicate.instances.push(definition("one"));
    assert!(host.publish(duplicate).is_err());
    let mut missing_metadata = snapshot(1, controller.clone());
    missing_metadata.metadata.clear();
    assert!(host.publish(missing_metadata).is_err());
    let mut wrong = snapshot(1, controller.clone());
    wrong.controllers = BTreeMap::from([("other".into(), controller.clone())]);
    assert!(host.publish(wrong).is_err());
    let mismatched = ServingController::default();
    mismatched.bind_instance("other").unwrap();
    let mut wrong_binding = snapshot(1, controller.clone());
    wrong_binding.controllers.insert("one".into(), mismatched);
    assert!(host.publish(wrong_binding).is_err());
    host.publish(snapshot(1, controller.clone())).unwrap();
    assert!(host.publish(snapshot(1, controller.clone())).is_err());
    assert!(!host.instances().await.unwrap().items[0].active);
    assert_eq!(host.instances().await.unwrap().items[0].status, "stopped");
    let generation = controller
        .reload(|_, _| async { Ok::<_, ControllerError>(()) })
        .await
        .unwrap();
    let mut session = controller.queue(generation).unwrap();
    session.start().unwrap();
    let item = &host.instances().await.unwrap().items[0];
    assert_eq!(
        item.generation.as_deref(),
        Some(generation.0.to_string().as_str())
    );
    assert_eq!(item.running, 1);
    assert_eq!(item.status, "running");
    assert!(item.admission_open.unwrap());
    assert_eq!(item.environment_variables[0].masked, "********");
    assert_eq!(item.required_environment[0].present, Some(true));
    assert_eq!(item.required_environment[1].present, None);
    controller
        .control(
            generation,
            Control::Close {
                request_id: "close".into(),
                lease_seconds: Some(30),
            },
        )
        .unwrap();
    assert_eq!(
        host.instances().await.unwrap().items[0].admission_open,
        Some(false)
    );
    let replacement = controller
        .reload(|_, _| async { Ok::<_, ControllerError>(()) })
        .await
        .unwrap();
    let current = host.instances().await.unwrap();
    assert_eq!(
        current.items[0].generation.as_deref(),
        Some(replacement.0.to_string().as_str())
    );
    assert_eq!(current.items[0].running, 0);
    controller.stop().await;
    assert!(!host.instances().await.unwrap().items[0].active);
}
#[tokio::test]
async fn query_authority_redaction_and_missing_identity() {
    let host = ConsoleHost::default();
    let schema = Schema::build(
        ConsoleQuery(Arc::new(host.clone())),
        EmptyMutation,
        EmptySubscription,
    )
    .finish();
    let query = "{ consoleInstances { profile revision items { id sourceId sourceKind isDefault enabledAtLaunch status statusDetail active generation environmentVariables { name isSet masked } requiredEnvironment { name present } } } consoleInstance(identity: \"missing\") { item { id } } opsOverview { revision instances { id status } workflows { sourceId workflowId entryStepId steps { id transitions { toStepId } } nodes { id } } workflowsTruncated runs { instanceId sessionId status activeStepIds updatedAt } runsTruncated } }";
    assert!(!schema.execute(query).await.errors.is_empty());
    let principal = ConsolePrincipal {
        authenticated: true,
        scope: Scope::Read,
    };
    let unavailable = schema
        .execute(Request::new(query).data(principal.clone()))
        .await;
    assert!(!unavailable.errors.is_empty());
    host.publish(snapshot(1, ServingController::default()))
        .unwrap();
    let result = schema.execute(Request::new(query).data(principal)).await;
    assert!(result.errors.is_empty(), "{:?}", result.errors);
    let json = serde_json::to_string(&result.data).unwrap();
    assert!(json.contains("TOKEN") && json.contains("********"));
    assert!(json.contains("source-1") && json.contains("session-1"));
    assert!(!json.contains("secret-value") && !json.contains("/private/path"));
    assert!(json.contains("\"item\":null"));
}

#[tokio::test]
async fn overview_requires_explicit_inventory() {
    let host = ConsoleHost::default();
    let mut input = snapshot(1, ServingController::default());
    input.overview = None;
    host.publish(input).unwrap();
    assert!(host.instances().await.is_ok());
    assert!(host.overview().await.is_err());
    let mut failed = snapshot(2, ServingController::default());
    failed.overview = Some(Arc::new(|| Err(())));
    host.publish(failed).unwrap();
    assert!(host.overview().await.is_err());
}

#[tokio::test]
async fn overview_callback_observes_changes_without_profile_revision() {
    let host = ConsoleHost::default();
    let mut input = snapshot(1, ServingController::default());
    let live = Arc::new(std::sync::RwLock::new(HostOverviewData {
        workflows: vec![],
        workflows_truncated: false,
        runs: vec![],
        runs_truncated: false,
    }));
    let source = live.clone();
    input.overview = Some(Arc::new(move || Ok(source.read().map_err(|_| ())?.clone())));
    host.publish(input).unwrap();
    assert!(host.overview().await.unwrap().runs.is_empty());
    live.write().unwrap().runs.push(OpsOverviewRun {
        instance_id: "one".into(),
        session_id: "run-2".into(),
        workflow_id: "workflow".into(),
        status: "running".into(),
        current_step_id: None,
        active_step_ids: vec![],
        updated_at: "2026-12-01T00:00:01Z".into(),
    });
    let updated = host.overview().await.unwrap();
    assert_eq!(updated.revision, 1);
    assert_eq!(updated.runs[0].session_id, "run-2");
}
