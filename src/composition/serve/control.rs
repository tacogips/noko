//! Local operator-only JSON-lines protocol.
//!
//! A client write-side half-close ends the connection, cancelling the active
//! request and discarding any queued requests.
use serde_json::{Value, json};
use std::{future::Future, sync::Arc};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{UnixListener, UnixStream},
};
use tokio_util::sync::CancellationToken;

#[path = "acp_registry.rs"]
pub(crate) mod acp_registry;

pub(crate) struct ServeState {
    pub(crate) monitor_store: Arc<noko_store_sqlite::SqliteStore>,
    pub(crate) monitor_notifier: Option<Arc<super::lifecycle::monitor_resume::ResumeNotifier>>,
    pub(crate) execution: Arc<crate::composition::execution_factory::RequestExecutionFactory>,
    pub(crate) cancel: CancellationToken,
    pub(crate) profile_root: Option<std::path::PathBuf>,
    pub(crate) app_root: std::path::PathBuf,
    pub(crate) project_root: std::path::PathBuf,
}

pub(super) async fn serve(
    listener: UnixListener,
    token: String,
    state: Arc<ServeState>,
    cancel: CancellationToken,
    handoff: Arc<HandoffService>,
    executable: std::path::PathBuf,
) -> Result<(), String> {
    let token = Arc::new(token);
    let mut tasks = tokio::task::JoinSet::new();
    loop {
        tokio::select! {
            () = cancel.cancelled() => break,
            _ = tasks.join_next(), if !tasks.is_empty() => {},
            accepted = listener.accept(), if tasks.len() < 32 => {
                let (stream, _) = accepted.map_err(|e| e.to_string())?;
                if stream.peer_cred().map_or(true, |cred| cred.uid() != noko_fsafe::current_euid()) { continue; }
                let token = token.clone();
                let state = state.clone();
                let child = cancel.child_token();
                let handoff = handoff.clone();
                let executable = executable.clone();
                tasks.spawn(async move {
                    connection(stream, &child, |line| {
                        let token = token.clone();
                        let state = state.clone();
                        let child = child.clone();
                        let handoff = handoff.clone();
                        let executable = executable.clone();
                        async move { request_with_runtime(&line, &token, &state, &child, &handoff, Some(executable)).await }
                    }).await;
                    child.cancel();
                });
            }
        }
    }
    tasks.shutdown().await;
    Ok(())
}

const MAX_LINE: usize = 65536;

// Keep bytes read while a request is running even if that request finishes first.
async fn connection<F, Fut>(stream: UnixStream, cancel: &CancellationToken, mut dispatch: F)
where
    F: FnMut(Vec<u8>) -> Fut,
    Fut: Future<Output = Value>,
{
    connection_observed(stream, cancel, &mut dispatch, |_| {}).await;
}

async fn connection_observed<F, Fut, O>(
    stream: UnixStream,
    cancel: &CancellationToken,
    mut dispatch: F,
    mut observed: O,
) where
    F: FnMut(Vec<u8>) -> Fut,
    Fut: Future<Output = Value>,
    O: FnMut(&[u8]),
{
    let (mut read, mut write) = stream.into_split();
    let mut buffered = Vec::new();
    let mut chunk = [0; 4096];
    loop {
        let line = loop {
            if let Some(end) = buffered.iter().position(|byte| *byte == b'\n') {
                if end + 1 > MAX_LINE {
                    return;
                }
                break buffered.drain(..=end).collect();
            }
            if buffered.len() >= MAX_LINE {
                return;
            }
            let limit = (MAX_LINE - buffered.len()).min(chunk.len());
            let count = tokio::select! {
                () = cancel.cancelled() => return,
                result = read.read(&mut chunk[..limit]) => match result {
                    Ok(0) | Err(_) => return,
                    Ok(count) => count,
                },
            };
            buffered.extend_from_slice(&chunk[..count]);
        };
        let task = dispatch(line);
        tokio::pin!(task);
        let mut response = loop {
            let limit = (MAX_LINE - buffered.len()).min(chunk.len());
            tokio::select! {
                () = cancel.cancelled() => return,
                result = &mut task => break result,
                // Probe one byte when the queue is full. EOF must still cancel
                // the active request; additional input exceeds the queue bound.
                result = read.read(&mut chunk[..limit.max(1)]) => match result {
                    Ok(0) | Err(_) => return,
                    Ok(_) if limit == 0 => return,
                    Ok(count) => {
                        buffered.extend_from_slice(&chunk[..count]);
                        observed(&buffered);
                    },
                },
            }
        };
        response.sort_all_objects();
        let mut bytes = match serde_json::to_vec(&response) {
            Ok(bytes) => bytes,
            Err(_) => return,
        };
        bytes.push(b'\n');
        tokio::select! {
            () = cancel.cancelled() => return,
            result = write.write_all(&bytes) => if result.is_err() { return; },
        }
    }
}

#[cfg(test)]
async fn request(
    line: &[u8],
    token: &str,
    state: &ServeState,
    cancel: &CancellationToken,
    handoff: &HandoffService,
) -> Value {
    request_with_runtime(line, token, state, cancel, handoff, None).await
}

async fn request_with_runtime(
    line: &[u8],
    token: &str,
    state: &ServeState,
    cancel: &CancellationToken,
    handoff: &HandoffService,
    executable: Option<std::path::PathBuf>,
) -> Value {
    let parsed: Value = match serde_json::from_slice(line) {
        Ok(value) => value,
        Err(_) => return json!({"ok": false, "error": "invalid request"}),
    };
    let supplied = parsed.get("token").and_then(Value::as_str).unwrap_or("");
    if !same_token(supplied.as_bytes(), token.as_bytes()) {
        return json!({"ok": false, "error": "unauthorized"});
    }
    let op = parsed.get("op").and_then(Value::as_str).unwrap_or("");
    if op == "tui.manual_control" {
        return super::tui_monitor::manual_control_blocking(
            state.monitor_store.clone(),
            state.monitor_notifier.clone(),
            parsed.get("args").cloned().unwrap_or(Value::Null),
        )
        .await;
    }
    if op == "tui.monitor" {
        return match super::tui_monitor::snapshot(&state.monitor_store) {
            Ok(value) => json!({"ok": true, "result": value}),
            Err(_) => json!({"ok": false, "error": "unable to read monitor snapshot"}),
        };
    }
    if let Some(response) = handoff
        .dispatch_with_optional_runtime(
            op,
            parsed.get("args").unwrap_or(&Value::Null),
            &state.app_root,
            &state.project_root,
            executable.map(|executable| super::tui_plugin::PluginRuntime {
                registry: state.execution.registry.clone(),
                executable,
                cancel: cancel.clone(),
            }),
        )
        .await
    {
        return response;
    }
    if !matches!(
        op,
        "instance.reload"
            | "instance.run"
            | "instance.executions"
            | "instance.cancel"
            | "environment.status"
            | "environment.reload"
    ) {
        return json!({"ok": false, "error": "unknown operation"});
    }
    match crate::composition::instances::profile::scope(
        state.profile_root.clone(),
        crate::composition::instances::handle_control(
            op,
            parsed.get("args").unwrap_or(&Value::Null),
            state,
            cancel,
        ),
    )
    .await
    {
        Ok(result) => json!({"ok": true, "result": result}),
        Err(error) => json!({"ok": false, "error": error}),
    }
}

/// Shared handoff authority owned by a single serve lifecycle.
pub(crate) struct HandoffService {
    pub registry: Arc<acp_registry::AcpRegistry>,
    pub app_root: std::path::PathBuf,
    pub redactor: noko_redact::Redactor,
    pub env: noko_sandbox::EnvMap,
}

impl HandoffService {
    pub fn new(app_root: std::path::PathBuf, redactor: noko_redact::Redactor) -> Self {
        Self {
            registry: Arc::new(acp_registry::AcpRegistry::new()),
            app_root,
            redactor,
            env: Default::default(),
        }
    }

    pub async fn dispatch(
        &self,
        op: &str,
        args: &Value,
        app_root: &std::path::Path,
        project_root: &std::path::Path,
    ) -> Option<Value> {
        self.dispatch_with_optional_runtime(op, args, app_root, project_root, None)
            .await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn dispatch_with_plugin_runtime(
        &self,
        op: &str,
        args: &Value,
        app_root: &std::path::Path,
        project_root: &std::path::Path,
        registry: noko_plugin::invocation::PluginInvocationRegistry,
        executable: std::path::PathBuf,
        cancel: CancellationToken,
    ) -> Option<Value> {
        self.dispatch_with_optional_runtime(
            op,
            args,
            app_root,
            project_root,
            Some(super::tui_plugin::PluginRuntime {
                registry,
                executable,
                cancel,
            }),
        )
        .await
    }

    async fn dispatch_with_optional_runtime(
        &self,
        op: &str,
        args: &Value,
        app_root: &std::path::Path,
        project_root: &std::path::Path,
        runtime: Option<super::tui_plugin::PluginRuntime>,
    ) -> Option<Value> {
        let read_thread = |thread: &str| {
            let thread = thread.parse().map_err(|_| "HANDOFF_INVALID_THREAD")?;
            let clock: Arc<dyn noko_clock::Clock> = Arc::new(noko_clock::SystemClock);
            let db = noko_orchestrator::db::open(
                &self.app_root.join("bot/orchestrator.sqlite"),
                clock.as_ref(),
            )
            .map_err(|_| "HANDOFF_INVALID_THREAD")?;
            let store = noko_orchestrator::research::ResearchThreadStore::new(
                db,
                clock,
                self.redactor.clone(),
            )
            .map_err(|_| "HANDOFF_INVALID_THREAD")?;
            noko_app_core::canonical_thread::CanonicalThread::read(&store, thread)
                .map_err(|_| "HANDOFF_INVALID_THREAD")
        };
        let context = HandoffContext {
            registry: &self.registry,
            read_thread: &read_thread,
            redactor: &self.redactor,
            env: &self.env,
        };
        tui_dispatch_with_runtime(
            op,
            args,
            app_root,
            project_root,
            Some(&context),
            runtime.as_ref(),
        )
        .await
    }
}

/// Dispatch a TUI operation without a handoff authority in tests.
#[cfg(test)]
pub(crate) async fn tui_dispatch(
    op: &str,
    args: &Value,
    app_root: &std::path::Path,
    project_root: &std::path::Path,
) -> Option<Value> {
    tui_dispatch_with_handoff(op, args, app_root, project_root, None).await
}

/// Dependencies supplied by the host lifecycle for canonical handoff requests.
#[allow(dead_code)]
pub(crate) struct HandoffContext<'a> {
    pub registry: &'a acp_registry::AcpRegistry,
    pub read_thread: &'a (
            dyn Fn(&str) -> Result<noko_app_core::canonical_thread::CanonicalThread, &'static str>
                + Sync
        ),
    pub redactor: &'a noko_redact::Redactor,
    pub env: &'a noko_sandbox::EnvMap,
}

/// Dispatch with an injectable host-owned ACP registry and canonical thread producer.
#[cfg(test)]
pub(crate) async fn tui_dispatch_with_handoff(
    op: &str,
    args: &Value,
    app_root: &std::path::Path,
    project_root: &std::path::Path,
    handoff: Option<&HandoffContext<'_>>,
) -> Option<Value> {
    tui_dispatch_with_runtime(op, args, app_root, project_root, handoff, None).await
}

async fn tui_dispatch_with_runtime(
    op: &str,
    args: &Value,
    app_root: &std::path::Path,
    project_root: &std::path::Path,
    handoff: Option<&HandoffContext<'_>>,
    runtime: Option<&super::tui_plugin::PluginRuntime>,
) -> Option<Value> {
    #[cfg(test)]
    transport_tests::observe(app_root, op, args);
    let result = match op {
        "tui.drones" => tui_drones(app_root).map_err(|_| "unable to read drone snapshot".into()),
        "tui.tasks" => crate::composition::instances::tui_snapshot::tasks(app_root)
            .map_err(|_| "unable to read task snapshot".into()),
        "tui.workflows" => Ok(tui_workflows(app_root, project_root)),
        "tui.plugins" => crate::composition::instances::tui_snapshot::plugins(app_root),
        "tui.handoff" => async {
            let context = handoff.ok_or("HANDOFF_NO_SESSION: no confined ACP client registered")?;
            let session = args
                .get("target")
                .and_then(Value::as_str)
                .ok_or("HANDOFF_NO_SESSION: no confined ACP client registered")?;
            if !context.registry.contains(session).await {
                return Err("HANDOFF_NO_SESSION: no confined ACP client registered");
            }
            let thread_ref = args
                .get("thread_ref")
                .and_then(Value::as_str)
                .ok_or("HANDOFF_INVALID_THREAD")?;
            let thread = (context.read_thread)(thread_ref)?;
            context
                .registry
                .handoff(session, &thread, context.redactor)
                .await?;
            Ok(json!({}))
        }
        .await
        .map_err(str::to_owned),
        "tui.settings" => crate::composition::instances::tui_snapshot::settings(app_root),
        "tui.cancel_drone" => tui_cancel_drone(app_root, args).map(|id| json!({"inbox_id": id})),
        "tui.answer" | "tui.approve" => tui_decide(app_root, op, args),
        "tui.plugin" | "tui.set_sandbox_ceiling" => {
            super::tui_plugin::dispatch(
                app_root,
                op,
                args,
                handoff.map(|h| h.env).unwrap_or(&Default::default()),
                runtime,
            )
            .await
        }
        "tui.task" | "tui.settings_change" => {
            crate::composition::instances::tui_control::dispatch(op, args, app_root)
                .expect("known TUI operation")
        }
        _ => return None,
    };
    Some(match result {
        Ok(value) => json!({"ok": true, "result": value}),
        Err(error) => json!({"ok": false, "error": error}),
    })
}

#[cfg(test)]
#[path = "control_transport_tests.rs"]
pub(super) mod transport_tests;

fn tui_decide(app_root: &std::path::Path, op: &str, args: &Value) -> Result<Value, String> {
    use noko_orchestrator::{
        approval::{ApprovalAuthority, ProposalDecision},
        control::DeterministicControl,
        ids::{DroneId, EscalationRequestId, ProposalId},
        inbox::Inbox,
        state::{DroneStore, EscalationAnswer},
    };
    let field = |name: &str| {
        args.get(name)
            .and_then(Value::as_str)
            .ok_or_else(|| format!("missing {name}"))
    };
    let clock: Arc<dyn noko_clock::Clock> = Arc::new(noko_clock::SystemClock);
    let path = app_root.join("bot/orchestrator.sqlite");
    let open = || noko_orchestrator::db::open(&path, clock.as_ref()).map_err(|e| e.to_string());
    let inbox = Inbox::new(open()?, clock.clone()).map_err(|e| e.to_string())?;
    let tasks_dir = app_root.join("tasks");
    noko_fsafe::ensure_private_dir(&tasks_dir, &Default::default()).map_err(|e| e.to_string())?;
    let tasks = noko_tasks::SqliteTaskStore::open(&tasks_dir.join("tasks.sqlite"), clock.clone())
        .map_err(|e| e.to_string())?;
    let redactor = noko_redact::Redactor::new();
    let store = DroneStore::new(open()?, clock.clone(), redactor.clone());
    let approval = ApprovalAuthority::new(open()?, clock.as_ref(), redactor);
    let mut control = DeterministicControl::new(
        store,
        &inbox,
        approval,
        &tasks,
        clock.as_ref(),
        open()?,
        None,
    );
    match op {
        "tui.answer" => {
            let drone = field("drone_id")?
                .parse::<DroneId>()
                .map_err(|_| "invalid drone id")?;
            let request = field("request_id")?
                .parse::<EscalationRequestId>()
                .map_err(|_| "invalid request id")?;
            let answer = match (
                args.get("option").and_then(Value::as_str),
                args.get("text").and_then(Value::as_str),
            ) {
                (Some(option), None) => EscalationAnswer::OptionId(option.to_owned()),
                (None, Some(text)) => EscalationAnswer::Text(text.to_owned()),
                _ => return Err("provide exactly one answer option or text".into()),
            };
            let id = control
                .answer(drone, request, answer)
                .map_err(|e| e.to_string())?;
            Ok(json!({"inbox_id": i64::from(id)}))
        }
        "tui.approve" => {
            let proposal = field("proposal_id")?
                .parse::<ProposalId>()
                .map_err(|_| "invalid proposal id")?;
            let decision = match field("decision")? {
                "approve" => ProposalDecision::Approve,
                "reject" => ProposalDecision::Reject,
                _ => return Err("invalid proposal decision".into()),
            };
            control
                .approve(proposal, decision)
                .map_err(|e| e.to_string())?;
            Ok(json!({"resolved": true}))
        }
        _ => Err("unknown operation".into()),
    }
}

fn tui_drones(app_root: &std::path::Path) -> Result<Value, String> {
    let clock: Arc<dyn noko_clock::Clock> = Arc::new(noko_clock::SystemClock);
    let db = noko_orchestrator::db::open(&app_root.join("bot/orchestrator.sqlite"), clock.as_ref())
        .map_err(|error| error.to_string())?;
    let store = noko_orchestrator::state::DroneStore::new(db, clock, noko_redact::Redactor::new());
    let drones = store
        .list(&noko_orchestrator::state::DroneFilter::default())
        .map_err(|error| error.to_string())?;
    serde_json::to_value(drones).map_err(|error| error.to_string())
}

fn tui_workflows(app_root: &std::path::Path, project_root: &std::path::Path) -> Value {
    use noko_orchestrator::launcher::WorkflowCatalogPort;
    let catalog = crate::composition::drones::CompositionWorkflowCatalog::new(
        project_root.to_path_buf(),
        app_root.to_path_buf(),
    );
    json!(
        catalog
            .list()
            .into_iter()
            .map(|entry| json!({
                "id": entry.workflow_id,
                "digest": entry.content_sha256,
                "diff": tui_workflow_diff(app_root, project_root, &entry.workflow_id),
            }))
            .collect::<Vec<_>>()
    )
}

// Compare the latest two verified history manifests on the host. The client
// receives display text, not filesystem access or authority over the comparison.
fn tui_workflow_diff(
    app_root: &std::path::Path,
    project_root: &std::path::Path,
    id: &str,
) -> Option<Value> {
    use noko_registry::{
        catalog::{Catalog, CatalogScope, WorkflowQuery, WorkflowScope},
        mutable::MutableRegistry,
        wfhistory::{
            identity::{BundleIdentity, HistoryScope, HistorySourceKind},
            root::open_history_root,
        },
    };
    let home = app_root.join("workflows");
    let registry = MutableRegistry::with_history_home(
        home.join("temporary-workflows"),
        app_root.join("tmp"),
        app_root.to_path_buf(),
    );
    let catalog = Catalog::new(project_root.to_path_buf(), home, registry);
    let (entry, bundle) = catalog
        .load_resolved(&WorkflowQuery {
            name: id.to_owned(),
            scope: WorkflowScope::Auto,
            origin_id: None,
            include_deactivated: true,
        })
        .ok()?;
    if !entry.mutable {
        return None;
    }
    let path = bundle.configured_workflow_directory.canonicalize().ok()?;
    let ownership = path.to_str()?.to_owned();
    let target = BundleIdentity {
        workflow_id: entry.workflow_id,
        source_scope: match entry.scope {
            CatalogScope::Project => HistoryScope::Project,
            CatalogScope::User => HistoryScope::User,
        },
        source_kind: HistorySourceKind::AuthoredWorkflow,
        workflow_directory: ownership.clone(),
        ownership_root: ownership,
        package_directory: None,
        package_name: None,
        package_version: None,
        workflow_contract_version: None,
        source_mutable: true,
    };
    let store = open_history_root(&target, project_root, app_root, None, None).ok()?;
    let versions = store.list_bundles(&target, 2, None).ok()?;
    let [new, old] = versions.as_slice() else {
        return None;
    };
    let mut lines = Vec::new();
    for file in &old.files {
        if !new.files.iter().any(|candidate| candidate == file) {
            lines.push(format!("- {} {}", file.relative_path, file.content_digest));
        }
    }
    for file in &new.files {
        if !old.files.iter().any(|candidate| candidate == file) {
            lines.push(format!("+ {} {}", file.relative_path, file.content_digest));
        }
    }
    if lines.is_empty() {
        lines.push("No file changes".into());
    }
    Some(json!({"from": old.snapshot_id, "to": new.snapshot_id, "text": lines.join("\n")}))
}

// Use the same durable, attempt-guarded control path as `noko drone cancel`.
// The socket authenticates the local owner before this function is called.
fn tui_cancel_drone(app_root: &std::path::Path, args: &Value) -> Result<i64, String> {
    use noko_orchestrator::{
        approval::ApprovalAuthority, control::DeterministicControl, ids::DroneId, inbox::Inbox,
        state::DroneStore,
    };
    let drone = args
        .get("drone_id")
        .and_then(Value::as_str)
        .ok_or("missing drone id")?
        .parse::<DroneId>()
        .map_err(|_| "invalid drone id")?;
    let clock: Arc<dyn noko_clock::Clock> = Arc::new(noko_clock::SystemClock);
    let path = app_root.join("bot/orchestrator.sqlite");
    let open = || noko_orchestrator::db::open(&path, clock.as_ref()).map_err(|e| e.to_string());
    let inbox = Inbox::new(open()?, clock.clone()).map_err(|e| e.to_string())?;
    let tasks_dir = app_root.join("tasks");
    noko_fsafe::ensure_private_dir(&tasks_dir, &Default::default()).map_err(|e| e.to_string())?;
    let tasks = noko_tasks::SqliteTaskStore::open(&tasks_dir.join("tasks.sqlite"), clock.clone())
        .map_err(|e| e.to_string())?;
    let redactor = noko_redact::Redactor::new();
    let store = DroneStore::new(open()?, clock.clone(), redactor.clone());
    let approval = ApprovalAuthority::new(open()?, clock.as_ref(), redactor);
    let mut control = DeterministicControl::new(
        store,
        &inbox,
        approval,
        &tasks,
        clock.as_ref(),
        open()?,
        None,
    );
    control
        .cancel(drone)
        .map(i64::from)
        .map_err(|e| e.to_string())
}

fn same_token(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    a.iter().zip(b).fold(0u8, |acc, (a, b)| acc | (a ^ b)) == 0
}

#[cfg(test)]
#[path = "control_tests.rs"]
mod tests;
