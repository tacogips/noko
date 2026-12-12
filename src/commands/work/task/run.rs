use super::claimed;
use crate::{
    cli::exit::ExitStatus,
    composition::{
        Composition,
        execution::{
            build::{LocalExecutionConfig, build_for_work},
            resolve,
        },
        session_store::LocalSessionStore,
    },
};
use noko_clock::{Clock, SystemClock};
use noko_graphql::{
    handover::{
        HostTaskHandoverProvider, ReportAttemptInput, TaskHandoverProvider, encode_lease_token,
    },
    registry::{RegistryPrincipal, WorkflowJsonObject},
};
use noko_session::{SessionId, SessionSnapshot, model::SessionStatus};
use noko_work::{
    enums::TaskState,
    ids::{AttemptId, DecisionId, TaskId},
    model::TaskPlan,
    placement::resolver::{Host, Requirement},
    workstore::start::StartInput,
};
use ring::rand::{SecureRandom, SystemRandom};
use std::{path::Path, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

pub(super) async fn execute(
    ctx: &Composition,
    root: &Path,
    id: &str,
    cancel: CancellationToken,
) -> ExitStatus {
    match run(ctx, root, id, cancel).await {
        Ok(status) => status,
        Err(error) => {
            eprintln!("{error}");
            ExitStatus::Failure
        }
    }
}
async fn run(
    ctx: &Composition,
    root: &Path,
    id: &str,
    cancel: CancellationToken,
) -> Result<ExitStatus, String> {
    noko_work::workstore::open_read_only(root)
        .map_err(|e| e.to_string())?
        .ok_or("task is not runnable")?;
    let task_id = TaskId::new(id).map_err(|e| e.to_string())?;
    let task = noko_work::dispatch::LocalExecutionPreview::initialize(root, &task_id)
        .map_err(|e| e.to_string())?
        .into_task()
        .ok_or("task is not runnable")?;
    if !matches!(task.state, TaskState::Ready | TaskState::Scheduled) {
        return Err("task is not runnable".into());
    }
    let Some(TaskPlan::Workflow { workflow }) = task.plan.as_ref() else {
        return Err("task is not runnable".into());
    };
    let (scope, db_scope) = match workflow.scope.as_deref() {
        None | Some("auto") => (noko_registry::catalog::WorkflowScope::Auto, None),
        Some("project") => (
            noko_registry::catalog::WorkflowScope::Project,
            Some(noko_store_sqlite::workflows::PackageScope::Project),
        ),
        Some("user") => (
            noko_registry::catalog::WorkflowScope::User,
            Some(noko_store_sqlite::workflows::PackageScope::User),
        ),
        _ => return Err("invalid workflow scope".into()),
    };
    let runtime_cfg = ctx.runtime_config().map_err(|e| e.to_string())?;
    let store = LocalSessionStore::open_configured(ctx).map_err(|e| e.to_string())?;
    let snapshot = resolve::resolve_db_workflow(ctx, &store, &workflow.name, db_scope, false)
        .map_err(|e| e.to_string())?;
    let config = LocalExecutionConfig {
        sandbox_policy: None,
        working_dir: ctx.cwd.clone(),
        store,
        artifact_root: runtime_cfg.paths.artifact_root.clone(),
        scenario: None,
        workflow_ref: resolve::WorkflowRef::Registered(snapshot.record.id),
        scope,
    };
    let (execution, name, workflow_id) = build_for_work(ctx, config)
        .await
        .map_err(|e| e.to_string())?;
    // Callees are admitted before the attempt, as `noko run` admits them.
    let prepared = execution
        .prepare_work_callees(&name)
        .await
        .map_err(|e| e.message)?;
    let trusted = execution
        .resolve_definition(&name)
        .map_err(|e| format!("{e:?}"))?;
    let evidence =
        serde_json::json!({"workflow":trusted.definition.authored(), "payloads":trusted.payloads});
    let now = SystemClock.now();
    let session_id = SessionId::new(random_uuid()?).map_err(|e| e.to_string())?;
    let snapshot = SessionSnapshot {
        session_id: session_id.clone(),
        root_session_id: session_id,
        parent_session_id: None,
        workflow_id,
        status: SessionStatus::Created,
        failure_kind: None,
        current_step_id: trusted
            .definition
            .steps()
            .first()
            .map(|step| step.id.clone()),
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: serde_json::json!({}),
        recovery_lineage: None,
        metadata: serde_json::json!({}),
    };
    let attempt_id = AttemptId::new(random_uuid()?).map_err(|e| e.to_string())?;
    let decision_id = DecisionId::new(random_uuid()?).map_err(|e| e.to_string())?;
    let generation = random_uuid()?;
    let rng = SystemRandom::new();
    let mut launch = [0u8; 32];
    let mut credential = [0u8; 32];
    rng.fill(&mut launch)
        .map_err(|_| "random generation failed")?;
    rng.fill(&mut credential)
        .map_err(|_| "random generation failed")?;
    let host = Host {
        host_id: "local".into(),
        observed_at_ms: now.timestamp_millis(),
        capacity: Some(1),
        traits: Default::default(),
        plugins: Default::default(),
        backends: Default::default(),
    };
    let requirements = [Requirement {
        id: name.clone(),
        required_traits: Default::default(),
        plugin: None,
        backend: None,
    }];
    let owner = execution.owner_id();
    let store = execution.sqlite_store();
    let attempt = noko_server::work_execution::admit_start(
        &store,
        StartInput {
            task_id: &task_id,
            expected_version: task.version,
            attempt_id: &attempt_id,
            decision_id: &decision_id,
            snapshot: &snapshot,
            workflow_evidence: &evidence,
            owner: &owner,
            local_host: &host,
            workers: &[],
            requirements: &requirements,
            placement_maximum_age_ms: 300_000,
            claim_generation: &generation,
            launch_token: &launch,
            lease_credential: &credential,
            now,
        },
    )
    .map_err(|e| e.to_string())?;
    let binding = attempt.binding.clone();
    let lease_fence = binding.fence;
    let runtime = claimed::local_host_runtime(&owner, id, "local")?;
    let child = cancel.child_token();
    let stop = CancellationToken::new();
    let lost = CancellationToken::new();
    let lease = task.guard.lease.unwrap_or_default();
    let renewal = {
        let store = store.clone();
        let child = child.clone();
        let stop = stop.clone();
        let lost = lost.clone();
        tokio::spawn(async move {
            loop {
                tokio::select! { _ = stop.cancelled() => break, _ = tokio::time::sleep(Duration::from_millis(lease.heartbeat_ms.max(1))) => { let now = SystemClock.now(); let Some(expiry) = i64::try_from(lease.ttl_ms).ok().and_then(|ms| now.checked_add_signed(chrono::TimeDelta::milliseconds(ms))) else { lost.cancel(); child.cancel(); break; }; let ok = store.immediate_transaction(|tx| noko_work::workstore::lease::heartbeat(tx, &binding.session_id, binding.fence, now, expiry).map_err(|e| noko_session::StoreError::Backend(e.to_string()))).unwrap_or(false); if !ok { lost.cancel(); child.cancel(); break; } } }
            }
        })
    };
    let result = claimed::with_local_routes(
        prepared
            .as_ref()
            .unwrap_or(&execution)
            .claimed_executor(runtime.clone()),
    )
    .run(attempt, child)
    .await;
    stop.cancel();
    renewal.await.map_err(|e| e.to_string())?;
    let (snapshot, execution_failed) =
        match claimed::settlement_snapshot(result, &store, snapshot.session_id.as_str()) {
            Ok(settlement) => settlement,
            Err(error) => {
                if let Err(release) = claimed::release_failed_attempt(
                    &store,
                    snapshot.session_id.as_str(),
                    attempt_id.as_str(),
                    lease_fence,
                    &credential,
                ) {
                    return Err(format!("{error}; failed to release attempt: {release}"));
                }
                return Err(error);
            }
        };
    let provider = HostTaskHandoverProvider::new(
        root.to_owned(),
        store,
        runtime,
        Arc::new(SystemClock),
        std::num::NonZeroUsize::new(2).ok_or("invalid concurrency")?,
    );
    let actor = RegistryPrincipal {
        id: owner,
        locally_trusted: false,
        authoring: false,
    };
    let report = provider
        .report_attempt(
            &actor,
            ReportAttemptInput {
                attempt_id: attempt_id.as_str().into(),
                token: encode_lease_token(&credential),
                snapshot: WorkflowJsonObject::new(
                    serde_json::to_value(&snapshot).map_err(|e| e.to_string())?,
                )
                .ok_or("invalid snapshot")?,
                deliverables: vec![],
            },
        )
        .await
        .map_err(|e| format!("report failed: {e:?}"))?;
    if !report.errors.is_empty() {
        return Err("report failed".into());
    }
    claimed::print_result(
        id,
        attempt_id.as_str(),
        &snapshot,
        report.task_state.as_deref(),
        report.handover_id.as_deref(),
    );
    Ok(if lost.is_cancelled() || execution_failed {
        ExitStatus::Failure
    } else {
        claimed::exit_status(&snapshot)
    })
}

pub(super) fn random_uuid() -> Result<String, String> {
    let mut bytes = [0u8; 16];
    SystemRandom::new()
        .fill(&mut bytes)
        .map_err(|_| "random generation failed")?;
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    Ok(format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        bytes[0],
        bytes[1],
        bytes[2],
        bytes[3],
        bytes[4],
        bytes[5],
        bytes[6],
        bytes[7],
        bytes[8],
        bytes[9],
        bytes[10],
        bytes[11],
        bytes[12],
        bytes[13],
        bytes[14],
        bytes[15]
    ))
}
