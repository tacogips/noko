use std::{path::PathBuf, time::Duration};

use crate::{
    cli::exit::ExitStatus,
    composition::{
        Composition,
        execution::{
            build::{LocalExecutionConfig, build},
            resolve::WorkflowRef,
        },
        session_store::LocalSessionStore,
    },
};
use noko_graphql::{
    execution::{ExecuteWorkflowInput, LaunchControls},
    registry::WorkflowJsonObject,
};
use noko_registry::catalog::WorkflowScope;
use noko_server::workflow_ops::private_worker::{
    PrivateWorkerOutcome, PrivateWorkerRequest, WorkerFailureCode, serve_private_workflow_worker,
};
use noko_session::{
    SessionId,
    outputschema::{ValidationStatus, ValidatorOptions, validate_output},
};
use serde_json::Value;
use tokio_util::sync::CancellationToken;

pub(super) async fn run(ctx: &Composition, cancel: CancellationToken) -> ExitStatus {
    if let Err(error) = noko_sandbox::worker::WorkerGuestHome::verify(&ctx.home, &ctx.env) {
        return ExitStatus::child(error.exit_code());
    }
    let input = match super::read_stdin(&cancel).await {
        Ok(input) => input,
        Err(()) => return ExitStatus::child(130),
    };
    let result = serve_private_workflow_worker(
        std::io::Cursor::new(input),
        std::io::stdout().lock(),
        cancel,
        async |request, cancel| execute(ctx, request, cancel).await,
    )
    .await;
    result.map_or_else(
        |error| ExitStatus::child(error.exit_code()),
        |()| ExitStatus::Success,
    )
}

async fn execute(
    ctx: &Composition,
    request: PrivateWorkerRequest,
    cancel: CancellationToken,
) -> PrivateWorkerOutcome {
    let timeout = Duration::from_secs(request.plan().timeout_seconds().unwrap_or(600));
    let child = cancel.child_token();
    match tokio::time::timeout(timeout, execute_plan(ctx, &request, child.clone())).await {
        Ok(Some(payload)) => PrivateWorkerOutcome::Result {
            model: request.plan().workflow_id().to_owned(),
            payload,
        },
        Ok(None) => PrivateWorkerOutcome::Failure(WorkerFailureCode::ProviderError),
        Err(_) => {
            child.cancel();
            PrivateWorkerOutcome::Failure(WorkerFailureCode::Timeout)
        }
    }
}

async fn execute_plan(
    ctx: &Composition,
    request: &PrivateWorkerRequest,
    cancel: CancellationToken,
) -> Option<serde_json::Map<String, Value>> {
    let plan = request.plan();
    // The local execution API cannot select an entry step yet. Fail closed rather
    // than silently execute from the workflow default.
    if plan.entry_step_id().is_some() {
        return None;
    }
    let guest_root = tempfile::tempdir_in(&ctx.home).ok()?;
    let store = LocalSessionStore::open_db_file(
        &guest_root
            .path()
            .join("sessions/runtime-message-log.sqlite"),
    )
    .ok()?;
    let workflow_dir = PathBuf::from(plan.definition_root()).join(plan.workflow_id());
    let workflow_id =
        crate::composition::execution::resolve::seed_bundle_into_db(&store, &workflow_dir).ok()?;
    let execution = build(
        ctx,
        LocalExecutionConfig {
            sandbox_policy: None,
            working_dir: ctx.cwd.clone(),
            store,
            artifact_root: guest_root.path().join("artifacts"),
            scenario: None,
            workflow_ref: WorkflowRef::Registered(workflow_id),
            scope: WorkflowScope::Auto,
        },
    )
    .await
    .ok()?;
    let input = ExecuteWorkflowInput {
        topic: None,
        workflow_name: plan.workflow_id().to_owned(),
        runtime_variables: WorkflowJsonObject::new(Value::Object(plan.variables().clone())),
        instance_identity: None,
        node_patch: None,
        max_steps: plan.max_steps().and_then(|v| i32::try_from(v).ok()),
        max_concurrency: plan.max_concurrency().and_then(|v| i32::try_from(v).ok()),
        max_loop_iterations: None,
        disable_default_loop_guard: None,
        default_timeout_ms: None,
        bot_id: None,
        stall_recovery: None,
    };
    let result = execution
        .launch(
            input,
            LaunchControls {
                cancel: Some(cancel),
                session_started: None,
            },
        )
        .await
        .ok()?;
    if result.status != "completed" {
        return None;
    }
    let snapshot = execution
        .snapshot(&SessionId::new(&result.session_id).ok()?)
        .ok()??;
    let payload = snapshot
        .executions
        .iter()
        .rev()
        .find_map(|execution| execution.accepted_output.as_ref())?
        .as_object()?
        .clone();
    let status = validate_output(
        &Value::Object(plan.output_schema().clone()),
        &Value::Object(payload.clone()),
        true,
        &ValidatorOptions::default(),
    )
    .ok()?;
    (status == ValidationStatus::Accepted).then_some(payload)
}
