//! Remote task continuation over the authenticated handover API.
mod client;
mod release;
mod renew;
mod serve;
use self::client::{Client, ClientError, GraphqlTransport, payload};
use super::{claimed, run};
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
use chrono::{DateTime, Utc};
use noko_clock::{Clock, SystemClock};
use noko_work::{ids::TaskId, model::TaskPlan};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::{Path, PathBuf},
    sync::Arc,
};
use tokio_util::sync::CancellationToken;
const TAKEOVER: &str = "mutation($input:TakeoverTaskInput!){takeoverTask(input:$input){attemptId sessionId fence hostId expiresAt heartbeatToken heartbeatMs packet{handoverId digest resumeStepId} errors{code}}}";
const HANDOVER: &str = "query($taskId:String!,$handoverId:String){taskHandover(taskId:$taskId,handoverId:$handoverId){handover{handoverId digest resumeStepId} errors{code}}}";
const REPORT: &str = "mutation($input:ReportAttemptInput!){reportAttempt(input:$input){taskState handoverId errors{code}}}";

pub(super) async fn execute(
    action: &str,
    ctx: &Composition,
    root: &Path,
    id: Option<&str>,
    values: &BTreeMap<String, String>,
    flags: &BTreeSet<String>,
    cancel: CancellationToken,
) -> ExitStatus {
    if action == "serve" && !flags.contains("takeover") {
        eprintln!("task serve requires --takeover");
        return ExitStatus::Usage;
    }
    let Some(endpoint) = values.get("endpoint") else {
        eprintln!("task {action} requires --endpoint");
        return ExitStatus::Usage;
    };
    let endpoint = match url::Url::parse(endpoint) {
        Ok(url)
            if matches!(url.scheme(), "http" | "https")
                && url.host_str().is_some()
                && url.username().is_empty()
                && url.password().is_none() =>
        {
            url
        }
        _ => {
            eprintln!("invalid task endpoint");
            return ExitStatus::Usage;
        }
    };
    let traits = match parse_traits(values.get("traits")) {
        Ok(v) => v,
        Err(e) => {
            eprintln!("{e}");
            return ExitStatus::Usage;
        }
    };
    let Some(token) = values
        .get("auth-token-env")
        .and_then(|key| ctx.env.get(key))
        .filter(|s| !s.is_empty())
    else {
        eprintln!("handover authentication environment variable is missing or empty");
        return ExitStatus::Failure;
    };
    let client: Arc<dyn GraphqlTransport> = Arc::new(Client::new(endpoint, token.to_owned()));
    if action == "serve" {
        return serve::execute(ctx, root, values, flags, cancel, client, traits).await;
    }
    takeover(
        ctx,
        root,
        id.unwrap_or_default(),
        values,
        flags,
        cancel,
        client,
        traits,
        None,
    )
    .await
}
fn parse_traits(value: Option<&String>) -> Result<Option<Vec<String>>, &'static str> {
    value
        .map(|s| {
            let parts: Vec<_> = s.split(',').map(str::trim).map(str::to_owned).collect();
            if parts.iter().any(String::is_empty) {
                Err("--traits contains an empty item")
            } else {
                Ok(parts)
            }
        })
        .transpose()
}
#[allow(clippy::too_many_arguments)]
async fn takeover(
    ctx: &Composition,
    root: &Path,
    id: &str,
    values: &BTreeMap<String, String>,
    flags: &BTreeSet<String>,
    cancel: CancellationToken,
    client: Arc<dyn GraphqlTransport>,
    traits: Option<Vec<String>>,
    selected: Option<String>,
) -> ExitStatus {
    match do_takeover(
        ctx, root, id, values, flags, cancel, client, traits, selected,
    )
    .await
    {
        Ok(result) => result.status,
        Err(error) => {
            eprintln!("{}", error.message);
            error.status
        }
    }
}
#[derive(Clone, Copy, PartialEq, Eq)]
enum FailureKind {
    Fatal,
    Recoverable,
}
struct Failure {
    status: ExitStatus,
    message: String,
    kind: FailureKind,
}
struct TakeoverResult {
    status: ExitStatus,
    handover_id: Option<String>,
}
fn failure(e: impl std::fmt::Display) -> Failure {
    Failure {
        status: ExitStatus::Failure,
        message: e.to_string(),
        kind: FailureKind::Recoverable,
    }
}
fn client_failure(e: ClientError) -> Failure {
    let fatal = matches!(&e, ClientError::Invalid | ClientError::Status(400..=499))
        || matches!(&e, ClientError::Graphql(codes) if codes.iter().any(|code| code == "unauthorized"));
    Failure {
        status: ExitStatus::Failure,
        message: e.to_string(),
        kind: if fatal {
            FailureKind::Fatal
        } else {
            FailureKind::Recoverable
        },
    }
}
fn usage(e: impl std::fmt::Display) -> Failure {
    Failure {
        status: ExitStatus::Usage,
        message: e.to_string(),
        kind: FailureKind::Fatal,
    }
}
fn local_task(root: &Path, id: &str) -> Result<noko_work::task::Task, Failure> {
    noko_work::workstore::open_read_only(root)
        .map_err(failure)?
        .ok_or_else(|| failure("takeover endpoint must share this session store"))?;
    let id = TaskId::new(id).map_err(failure)?;
    noko_work::dispatch::LocalExecutionPreview::initialize(root, &id)
        .map_err(failure)?
        .into_task()
        .ok_or_else(|| failure("takeover endpoint must share this session store"))
}
#[allow(clippy::too_many_arguments)]
async fn do_takeover(
    ctx: &Composition,
    root: &Path,
    id: &str,
    values: &BTreeMap<String, String>,
    flags: &BTreeSet<String>,
    cancel: CancellationToken,
    client: Arc<dyn GraphqlTransport>,
    traits: Option<Vec<String>>,
    selected: Option<String>,
) -> Result<TakeoverResult, Failure> {
    let task = local_task(root, id)?;
    let Some(TaskPlan::Workflow { workflow }) = task.plan else {
        return Err(failure("task is not runnable"));
    };
    let serving = selected.is_some();
    let mut handover_id = selected.or_else(|| values.get("handover-id").cloned());
    if let Some(path) = values.get("packet") {
        let packet: Value =
            serde_json::from_slice(&std::fs::read(path).map_err(failure)?).map_err(failure)?;
        let packet_id = string(&packet, "handoverId")?;
        if handover_id.as_deref().is_some_and(|id| id != packet_id) {
            return Err(usage("packet handoverId differs from --handover-id"));
        }
        handover_id = Some(packet_id.to_owned());
        let data = client
            .post(HANDOVER, json!({"taskId":id,"handoverId":handover_id}))
            .await
            .map_err(client_failure)?;
        let remote = payload(&data, "taskHandover")
            .map_err(client_failure)?
            .get("handover")
            .ok_or_else(|| failure("handover not found"))?;
        if string(remote, "digest")? != string(&packet, "digest")? {
            return Err(failure("handover packet digest mismatch"));
        }
    }
    let working_dir = if let Some(path) = values.get("clone-into") {
        let path = PathBuf::from(path);
        let path = if path.is_absolute() {
            path
        } else {
            ctx.cwd.join(path)
        };
        if path.exists()
            && (!path.is_dir() || std::fs::read_dir(&path).map_err(failure)?.next().is_some())
        {
            return Err(usage("--clone-into must be an absent or empty directory"));
        }
        noko_fsafe::ensure_private_dir(&path, &Default::default()).map_err(failure)?;
        path
    } else {
        ctx.cwd.clone()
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
        _ => return Err(failure("invalid workflow scope")),
    };
    let runtime_cfg = ctx.runtime_config().map_err(usage)?;
    let store = LocalSessionStore::open(ctx).map_err(failure)?;
    let working_ctx = Composition {
        cwd: working_dir.clone(),
        ..ctx.clone()
    };
    let snapshot =
        resolve::resolve_db_workflow(&working_ctx, &store, &workflow.name, db_scope, false)
            .map_err(failure)?;
    let expected_digest = noko_store_sqlite::workflows::admission::compute_workflow_digest(
        &snapshot.record.definition_json,
        &snapshot.record.payloads_json,
        &snapshot.assets,
    );
    if expected_digest != snapshot.record.digest {
        return Err(failure("stored workflow digest mismatch"));
    }
    let authored = noko_workflow::validate::validate_authored_bytes(
        snapshot.record.definition_json.as_bytes(),
    )
    .map_err(|issues| {
        failure(
            issues
                .iter()
                .map(|i| format!("{}: {}", i.code, i.message))
                .collect::<Vec<_>>()
                .join("; "),
        )
    })?;
    noko_workflow::model::WorkflowDefinition::materialize(authored).map_err(failure)?;
    let config = LocalExecutionConfig {
        sandbox_policy: None,
        working_dir: working_dir.clone(),
        store,
        artifact_root: runtime_cfg.paths.artifact_root.clone(),
        scenario: None,
        workflow_ref: resolve::WorkflowRef::Registered(snapshot.record.id),
        scope,
    };
    let (execution, name, _) = build_for_work(ctx, config).await.map_err(failure)?;
    // Validate the workflow definition and admit callees before reserving a takeover attempt.
    execution
        .validate_workflow(&name)
        .map_err(|e| failure(e.message))?;
    let prepared = execution
        .prepare_work_callees(&name)
        .await
        .map_err(|e| failure(e.message))?;
    let data = client.post(TAKEOVER, json!({"input":{"taskId":id,"handoverId":handover_id,"traits":traits,"principal":values.get("principal"),"forceOrphan":flags.contains("force-orphan")}})).await.map_err(client_failure)?;
    let grant = payload(&data, "takeoverTask").map_err(client_failure)?;
    let attempt_id = string(grant, "attemptId")?.to_owned();
    let session_id = string(grant, "sessionId")?.to_owned();
    let token = string(grant, "heartbeatToken")?.to_owned();
    let fence = grant
        .get("fence")
        .and_then(Value::as_u64)
        .ok_or_else(|| failure("invalid takeover response"))?;
    let credential = noko_graphql::handover::decode_lease_token(&token)
        .map_err(|_| failure("invalid takeover credential"))?;
    let snapshot_session = session_id.clone();
    let startup = (|| -> Result<_, String> {
        let host_id = string(grant, "hostId").map_err(|e| e.message)?.to_owned();
        let binding = noko_graphql::handover::HandoverRuntimeBinding {
            task_id: id.into(),
            attempt_id: attempt_id.clone(),
            session_id,
            fence,
            host_id: host_id.clone(),
        };
        let expiry =
            DateTime::parse_from_rfc3339(string(grant, "expiresAt").map_err(|e| e.message)?)
                .map_err(|e| e.to_string())?
                .with_timezone(&Utc);
        let interval = grant
            .get("heartbeatMs")
            .and_then(Value::as_u64)
            .ok_or_else(|| "invalid takeover response".to_owned())?;
        let attempt = noko_server::work_execution::prepare_takeover(
            &execution.sqlite_store(),
            noko_server::work_execution::TakeoverGrant {
                workflow_name: name,
                binding,
                generation: run::random_uuid().map_err(|e| e.to_string())?,
                credential: credential.clone(),
            },
            SystemClock.now(),
        )
        .map_err(|e| e.to_string())?;
        execution
            .sqlite_store()
            .immediate_transaction(|tx| {
                noko_work::workstore::launch::mark_node_started(
                    tx,
                    &attempt.binding.session_id,
                    SystemClock.now(),
                )
                .map_err(|error| noko_session::StoreError::Backend(error.to_string()))
            })
            .map_err(|e| e.to_string())?;
        let host =
            claimed::local_host_runtime(&attempt.owner, id, &host_id).map_err(|e| e.to_string())?;
        Ok((attempt, host, expiry, interval))
    })();
    let (attempt, host, expiry, interval) = match startup {
        Ok(started) => started,
        Err(error) => {
            return Err(release_failure(
                &execution.sqlite_store(),
                &snapshot_session,
                &attempt_id,
                fence,
                &credential,
                error,
            ));
        }
    };
    let child = cancel.child_token();
    let stop = CancellationToken::new();
    let lost = CancellationToken::new();
    let renewal = tokio::spawn(renew::renew(
        client.clone(),
        attempt_id.clone(),
        token.clone(),
        interval,
        expiry,
        stop.clone(),
        child.clone(),
        lost.clone(),
    ));
    let result = claimed::with_local_routes(
        prepared
            .as_ref()
            .unwrap_or(&execution)
            .claimed_executor(host),
    )
    .run(attempt, child)
    .await;
    stop.cancel();
    if let Err(error) = renewal.await {
        return Err(release_failure(
            &execution.sqlite_store(),
            &snapshot_session,
            &attempt_id,
            fence,
            &credential,
            error.to_string(),
        ));
    }
    let (snapshot, execution_failed) =
        match claimed::settlement_snapshot(result, &execution.sqlite_store(), &snapshot_session) {
            Ok(settlement) => settlement,
            Err(error) => {
                return Err(release_failure(
                    &execution.sqlite_store(),
                    &snapshot_session,
                    &attempt_id,
                    fence,
                    &credential,
                    error,
                ));
            }
        };
    let data = client.post(REPORT,json!({"input":{"attemptId":attempt_id,"token":token,"snapshot":snapshot,"deliverables":[]}})).await.map_err(client_failure)?;
    let report = payload(&data, "reportAttempt").map_err(client_failure)?;
    if !serving {
        claimed::print_result(
            id,
            &attempt_id,
            &snapshot,
            report.get("taskState").and_then(Value::as_str),
            report.get("handoverId").and_then(Value::as_str),
        );
    }
    Ok(TakeoverResult {
        status: if lost.is_cancelled() || execution_failed {
            ExitStatus::Failure
        } else {
            claimed::exit_status(&snapshot)
        },
        handover_id: report
            .get("handoverId")
            .and_then(Value::as_str)
            .map(str::to_owned),
    })
}
fn release_failure(
    store: &noko_store_sqlite::SqliteStore,
    session: &str,
    attempt: &str,
    fence: u64,
    credential: &[u8],
    error: String,
) -> Failure {
    match release::failed_takeover(store, session, attempt, fence, credential) {
        Ok(()) => failure(error),
        Err(release) => failure(format!("{error}; failed to release attempt: {release}")),
    }
}
fn string<'a>(value: &'a Value, key: &str) -> Result<&'a str, Failure> {
    value
        .get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| failure("invalid handover response"))
}
