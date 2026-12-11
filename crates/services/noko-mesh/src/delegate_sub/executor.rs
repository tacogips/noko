//! Composition of authenticated Sub RPC handlers and durable execution.
use std::{collections::HashMap, io, path::PathBuf, sync::Arc};

use noko_orchestrator::{
    caps::{
        Executor, LaunchDigest, LaunchInputs, ResolvedLaunchPlan, WorkflowOrigin, WorkspaceSnapshot,
    },
    launcher::DroneLauncher,
};
use serde_json::Value;
use tokio::sync::{Mutex, watch};
use tokio_util::sync::CancellationToken;

use super::{
    SubProgress, SubSupervisorContext, SubTaskStore, WorkspaceImporter, check_delegate_ingress,
    check_requirements, supervise_admitted,
};
use crate::{
    bundle::{BundleCache, WorkflowBundle},
    identity::BoxFuture,
    ingress::{ConnPhase, MeshIngress},
    outbox::Outbox,
    rpc::{
        AnswerParams, CancelParams, CancelResult, DelegateAck, DelegateParams, ErrorCode, NodeRole,
        RpcError, WireMethod,
    },
    telemetry::{CapabilityConfig, QuotaProbe},
    transport::{InboundCtx, InboundHandler},
};

type Running = Arc<Mutex<HashMap<(String, u64), (CancellationToken, watch::Receiver<bool>)>>>;

/// Dependencies and runtime state for a Sub endpoint.
#[derive(Clone)]
pub struct SubExecutor {
    pub db: Arc<Mutex<SubTaskStore>>,
    pub launcher: Arc<dyn DroneLauncher>,
    pub outputs: Arc<Mutex<noko_orchestrator::output_ref::OutputStore>>,
    pub outbox: Arc<Mutex<Outbox>>,
    pub quota: Arc<dyn QuotaProbe>,
    pub caps: CapabilityConfig,
    pub sub_ceiling: noko_tasks::TopicSandboxCeiling,
    pub max_drones: u64,
    pub workspace: Arc<dyn WorkspaceImporter>,
    pub cache: Arc<BundleCache>,
    pub app_root: PathBuf,
    pub redactor: Arc<noko_redact::Redactor>,
    pub progress: Option<Arc<dyn SubProgress>>,
    running: Running,
    answer_delivery: Arc<Mutex<()>>,
    workspace_staging: Arc<crate::workspace_transport::WorkspaceStaging>,
    preparing: Arc<Mutex<()>>,
    activity: tokio::sync::broadcast::Sender<Vec<crate::rpc::ActiveTask>>,
}

impl SubExecutor {
    /// Create an executor with an empty in-memory set of running attempts.
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        db: Arc<Mutex<SubTaskStore>>,
        launcher: Arc<dyn DroneLauncher>,
        outputs: Arc<Mutex<noko_orchestrator::output_ref::OutputStore>>,
        outbox: Arc<Mutex<Outbox>>,
        quota: Arc<dyn QuotaProbe>,
        caps: CapabilityConfig,
        sub_ceiling: noko_tasks::TopicSandboxCeiling,
        max_drones: u64,
        workspace: Arc<dyn WorkspaceImporter>,
        cache: Arc<BundleCache>,
        app_root: PathBuf,
        redactor: Arc<noko_redact::Redactor>,
        progress: Option<Arc<dyn SubProgress>>,
    ) -> Self {
        let (activity, _) = tokio::sync::broadcast::channel(256);
        Self {
            db,
            launcher,
            outputs,
            outbox,
            quota,
            caps,
            sub_ceiling,
            max_drones,
            workspace,
            cache,
            app_root,
            redactor,
            progress,
            running: Arc::default(),
            answer_delivery: Arc::default(),
            workspace_staging: Arc::default(),
            preparing: Arc::default(),
            activity,
        }
    }

    /// Subscribe to snapshots captured at admission and release.
    pub fn activity_events(&self) -> tokio::sync::broadcast::Receiver<Vec<crate::rpc::ActiveTask>> {
        self.activity.subscribe()
    }

    fn publish_activity(
        &self,
        running: &HashMap<(String, u64), (CancellationToken, watch::Receiver<bool>)>,
    ) {
        let mut tasks: Vec<_> = running
            .keys()
            .map(|(task_id, attempt_id)| crate::rpc::ActiveTask {
                task_id: task_id.clone(),
                attempt_id: *attempt_id,
                state: "running".into(),
            })
            .collect();
        tasks.sort_by(|a, b| (&a.task_id, a.attempt_id).cmp(&(&b.task_id, b.attempt_id)));
        let _ = self.activity.send(tasks);
    }

    /// Reconcile persisted answer deliveries after the launcher has recovered.
    pub async fn reconcile_answers(&self) -> Result<usize, super::AnswerForwardError> {
        super::answer_delivery::reconcile_answers(
            &self.db,
            &self.answer_delivery,
            self.launcher.as_ref(),
        )
        .await
    }

    async fn delegate(
        &self,
        ctx: &InboundCtx,
        peer: &str,
        epoch: u64,
        req: DelegateParams,
    ) -> Result<DelegateAck, RpcError> {
        let ingress = MeshIngress {
            peer_authenticated: true,
            session_ready: true,
            negotiated_v2: true,
            sender_role: NodeRole::Main,
            receiver_role: NodeRole::Sub,
            method: WireMethod::DroneDelegate,
            stream_class: ctx.class,
            hop_count: req.hop_count,
            msg_epoch: req.epoch,
            known_epoch: epoch,
        };
        check_delegate_ingress(&ingress, peer, &req)
            .map_err(|e| error(e.error_code(), "delegation ingress rejected"))?;
        if let Some(existing) = self
            .db
            .lock()
            .await
            .existing_attempt(&req.task_id, req.attempt_id)
            .map_err(internal)?
        {
            return Ok(existing);
        }
        if let Err(reason) = check_requirements(
            &req,
            &self.caps,
            &self.quota.quotas().await,
            &self.cache,
            peer,
        ) {
            let result = self
                .db
                .lock()
                .await
                .refuse(&req.task_id, req.attempt_id)
                .map_err(internal)?;
            return Ok(match result {
                crate::rpc::QueryAttemptResult::Accepted => DelegateAck::DuplicateInFlight,
                crate::rpc::QueryAttemptResult::Rejected => DelegateAck::Rejected(reason),
            });
        }
        // Reject malformed identifiers before reserving durable capacity.
        req.topic_id
            .parse::<noko_tasks::TopicId>()
            .map_err(internal)?;
        noko_orchestrator::ids::AttemptId::try_from(req.attempt_id).map_err(internal)?;
        // Serialize workspace preparation without blocking cancellation of running tasks.
        let _preparing = self.preparing.lock().await;
        if let Some(existing) = self
            .db
            .lock()
            .await
            .existing_attempt(&req.task_id, req.attempt_id)
            .map_err(internal)?
        {
            return Ok(existing);
        }
        // Reserve capacity before workspace preparation, which may be expensive.
        let ack = self
            .db
            .lock()
            .await
            .admit(&req.task_id, req.attempt_id, self.max_drones)
            .map_err(internal)?;
        if ack != DelegateAck::Accepted {
            return Ok(ack);
        }
        let artifacts = self
            .workspace_staging
            .get(peer, epoch, &req.task_id, req.attempt_id)
            .await;
        let plan = match self.prepare_plan(&req, &artifacts).await {
            Ok(plan) => plan,
            Err(_) => {
                let result_ctx = super::SubResultContext {
                    task: &req.task_id,
                    target: peer,
                    epoch,
                    now_ms: super::current_ms(),
                    outbox_capacity: crate::outbox::DEFAULT_MAX_SIZE,
                };
                let mut store = self.db.lock().await;
                let mut outputs = self.outputs.lock().await;
                super::prepare_failure::commit(&mut store, &mut outputs, &req, &result_ctx)
                    .map_err(internal)?;
                return Ok(DelegateAck::Accepted);
            }
        };
        // Pair the terminal recheck with insertion so cancellation cannot miss
        // an attempt between these two operations.
        let mut running = self.running.lock().await;
        if let Some(DelegateAck::ReplayTerminal { status }) = self
            .db
            .lock()
            .await
            .existing(&req.task_id)
            .map_err(internal)?
        {
            return Ok(DelegateAck::ReplayTerminal { status });
        }
        let cancel = CancellationToken::new();
        let (done_tx, done_rx) = watch::channel(false);
        running.insert(
            (req.task_id.clone(), req.attempt_id),
            (cancel.clone(), done_rx),
        );
        self.publish_activity(&running);
        drop(running);
        let this = self.clone();
        let target = peer.to_owned();
        tokio::spawn(async move {
            let task = req.task_id.clone();
            let attempt = req.attempt_id;
            let context = SubSupervisorContext {
                store: &this.db,
                outputs: &this.outputs,
                launcher: this.launcher.as_ref(),
                workspace: this.workspace.as_ref(),
                task: &task,
                target: &target,
                epoch,
                wait_user_timeout_ms: req.wait_user_timeout_s.saturating_mul(1000),
                outbox_capacity: crate::outbox::DEFAULT_MAX_SIZE,
                redactor: &this.redactor,
                progress: this.progress.as_deref(),
            };
            let fallback_plan = if supervise_admitted(&context, &plan, cancel).await.is_err() {
                Some(plan)
            } else {
                None
            };
            let result_ctx = super::SubResultContext {
                task: &task,
                target: &target,
                epoch,
                now_ms: super::current_ms(),
                outbox_capacity: crate::outbox::DEFAULT_MAX_SIZE,
            };
            finish_failed_supervision(
                &this.db,
                &this.outputs,
                fallback_plan.as_ref(),
                false,
                &result_ctx,
                attempt,
            )
            .await;
            let _ = done_tx.send(true);
            let mut running = this.running.lock().await;
            running.remove(&(task, attempt));
            this.publish_activity(&running);
        });
        Ok(ack)
    }

    async fn prepare_plan(
        &self,
        req: &DelegateParams,
        artifacts: &[crate::framing::ArtifactHeader],
    ) -> io::Result<ResolvedLaunchPlan> {
        let id: crate::ids::MeshTaskId = req.task_id.parse().map_err(io::Error::other)?;
        let attempt = req.attempt_id.try_into().map_err(io::Error::other)?;
        let topic = req.topic_id.parse().map_err(io::Error::other)?;
        if req.workflow_sha256.len() != 64
            || !req.workflow_sha256.bytes().all(|b| b.is_ascii_hexdigit())
        {
            return Err(io::Error::other("invalid bundle digest"));
        }
        let bytes = std::fs::read(
            self.app_root
                .join("mesh/bundles")
                .join(format!("{}.json", req.workflow_sha256)),
        )?;
        let bundle: WorkflowBundle = serde_json::from_slice(&bytes).map_err(io::Error::other)?;
        if bundle.canonical_bytes()? != bytes || bundle.digest()? != req.workflow_sha256 {
            return Err(io::Error::other("bundle content mismatch"));
        }
        let payloads: noko_workflow::validate::NodePayloads = bundle
            .payloads
            .iter()
            .map(|(id, payload)| {
                Ok((
                    noko_workflow::model::NodeId::new(id).map_err(io::Error::other)?,
                    serde_json::from_str(payload).map_err(io::Error::other)?,
                ))
            })
            .collect::<io::Result<_>>()?;
        let root = self
            .workspace
            .prepare(&req.task_id, req.attempt_id, &req.workspace, artifacts)
            .await?;
        let workspace = if req.workspace.mode == crate::rpc::WorkspaceMode::None {
            WorkspaceSnapshot::None
        } else {
            WorkspaceSnapshot::Local { root }
        };
        let requested: noko_tasks::TopicSandboxCeiling =
            serde_json::from_value(serde_json::to_value(&req.policy).map_err(io::Error::other)?)
                .map_err(io::Error::other)?;
        let policy = noko_orchestrator::resolver::effective_policy(
            &requested,
            &requested,
            &self.sub_ceiling,
        );
        let executor = Executor::Local;
        let digest = LaunchDigest::compute(&LaunchInputs {
            payloads: payloads.clone(),
            workflow_sha256: req.workflow_sha256.clone(),
            params: req.params.clone(),
            workspace_snapshot: workspace.clone(),
            executor: executor.clone(),
            effective_policy: policy.clone(),
        })
        .map_err(io::Error::other)?;
        Ok(ResolvedLaunchPlan {
            payloads,
            drone_id: id.drone,
            attempt,
            topic,
            origin: WorkflowOrigin::Registered,
            caps: noko_orchestrator::resolver::derive_caps(&bundle.workflow),
            definition: bundle.workflow,
            definition_sha256: req.workflow_sha256.clone(),
            params: req.params.clone(),
            static_valid: true,
            policy_satisfied: true,
            effective_policy: policy,
            workspace,
            executor,
            previous_outputs: Vec::new(),
            digest,
        })
    }

    async fn cancel(&self, req: CancelParams) -> Result<CancelResult, RpcError> {
        let now = || u64::try_from(super::current_ms()).unwrap_or(0);
        let result = self
            .db
            .lock()
            .await
            .cancel(&req.task_id, req.attempt_id, false, now())
            .map_err(internal)?;
        if result != CancelResult::CancelPending {
            return Ok(result);
        }
        let running = self
            .running
            .lock()
            .await
            .get(&(req.task_id.clone(), req.attempt_id))
            .cloned();
        if let Some((token, mut done)) = running {
            token.cancel();
            let wait = async {
                while !*done.borrow_and_update() {
                    if done.changed().await.is_err() {
                        break;
                    }
                }
            };
            if tokio::time::timeout(std::time::Duration::from_secs(25), wait)
                .await
                .is_ok()
            {
                let stopped = now();
                let result = self
                    .db
                    .lock()
                    .await
                    .cancel(&req.task_id, req.attempt_id, true, stopped)
                    .map_err(internal)?;
                return Ok(if result == CancelResult::AlreadyTerminal {
                    CancelResult::CancelAck {
                        stopped_at_ms: stopped,
                    }
                } else {
                    result
                });
            }
        }
        Ok(CancelResult::CancelPending)
    }
}
// Complete failed supervision without writing an unused output for an already
// cancelled queued task. A failed output commit must still release capacity.
async fn finish_failed_supervision(
    db: &Mutex<SubTaskStore>,
    outputs: &Mutex<noko_orchestrator::output_ref::OutputStore>,
    plan: Option<&ResolvedLaunchPlan>,
    plan_failed: bool,
    ctx: &super::SubResultContext<'_>,
    attempt: u64,
) {
    let mut needs_release = plan_failed && plan.is_none();
    if let Some(plan) = plan {
        let mut store = db.lock().await;
        let already_terminal = matches!(
            store.existing(ctx.task),
            Ok(Some(DelegateAck::ReplayTerminal { .. }))
        );
        if !already_terminal {
            let mut outputs = outputs.lock().await;
            if let Err(error) =
                super::commit_empty_result(&mut store, &mut outputs, plan, ctx, "FailedError")
            {
                eprintln!("failed to commit delegated failure result: {error}");
                needs_release = true;
            }
        }
    }
    if needs_release && let Err(error) = db.lock().await.finish(ctx.task, attempt, "FailedError") {
        eprintln!("failed to release delegated admission: {error}");
    }
}

#[cfg(test)]
#[path = "executor_tests.rs"]
mod tests;

fn error(code: ErrorCode, message: &str) -> RpcError {
    RpcError {
        code: code.as_i64(),
        message: message.into(),
        data: None,
    }
}
fn internal(e: impl std::fmt::Display) -> RpcError {
    error(ErrorCode::InternalError, &e.to_string())
}
fn invalid(e: impl std::fmt::Display) -> RpcError {
    error(ErrorCode::InvalidParams, &e.to_string())
}

impl InboundHandler for SubExecutor {
    fn handle(&self, mut ctx: InboundCtx) -> BoxFuture<'_, Result<Value, RpcError>> {
        Box::pin(async move {
            let (peer, epoch) = match &ctx.session {
                ConnPhase::Ready {
                    version: 2,
                    peer_env,
                    peer_epoch,
                    ..
                } => (peer_env.clone(), *peer_epoch),
                _ => return Err(error(ErrorCode::PreReady, "session not ready")),
            };
            if ctx.artifact.is_some() {
                self.workspace_staging
                    .receive(&mut ctx, &peer, epoch, self.workspace.as_ref())
                    .await
                    .map_err(invalid)?;
                return Ok(Value::Null);
            }
            match ctx.method {
                WireMethod::DroneQueryAttempt => {
                    let req: crate::rpc::QueryAttemptParams =
                        serde_json::from_value(ctx.params).map_err(invalid)?;
                    let task = req
                        .task_id
                        .parse::<crate::ids::MeshTaskId>()
                        .map_err(invalid)?;
                    if req.epoch != epoch || task.origin.to_string() != peer {
                        return Err(error(ErrorCode::RoleForbidden, "attempt query rejected"));
                    }
                    let result = self
                        .db
                        .lock()
                        .await
                        .query_or_refuse(&req.task_id, req.attempt_id)
                        .map_err(internal)?;
                    serde_json::to_value(result).map_err(internal)
                }
                WireMethod::DroneDelegate => {
                    let req: DelegateParams =
                        serde_json::from_value(ctx.params.clone()).map_err(invalid)?;
                    serde_json::to_value(self.delegate(&ctx, &peer, epoch, req).await?)
                        .map_err(internal)
                }
                WireMethod::DroneAnswer => {
                    let req: AnswerParams = serde_json::from_value(ctx.params).map_err(invalid)?;
                    if req.epoch != epoch
                        || req
                            .task_id
                            .parse::<crate::ids::MeshTaskId>()
                            .map_err(internal)?
                            .origin
                            .to_string()
                            != peer
                    {
                        return Err(error(ErrorCode::RoleForbidden, "answer ingress rejected"));
                    }
                    let answer = serde_json::from_value(req.answer).map_err(invalid)?;
                    let result = super::answer_delivery::forward_answer(
                        &self.db,
                        &self.answer_delivery,
                        self.launcher.as_ref(),
                        &req.task_id,
                        req.attempt_id,
                        &req.request_id,
                        answer,
                    )
                    .await
                    .map_err(internal)?;
                    serde_json::to_value(result).map_err(internal)
                }
                WireMethod::DroneCancel => {
                    let req: CancelParams = serde_json::from_value(ctx.params).map_err(invalid)?;
                    if req.epoch != epoch
                        || req
                            .task_id
                            .parse::<crate::ids::MeshTaskId>()
                            .map_err(internal)?
                            .origin
                            .to_string()
                            != peer
                    {
                        return Err(error(ErrorCode::RoleForbidden, "cancel ingress rejected"));
                    }
                    serde_json::to_value(self.cancel(req).await?).map_err(internal)
                }
                _ => Err(error(ErrorCode::MethodNotFound, "unsupported method")),
            }
        })
    }
}

/// Best-effort progress notifications over an established mesh connection.
pub struct MeshProgress(pub crate::transport::MeshConnection);
impl SubProgress for MeshProgress {
    fn notify<'a>(
        &'a self,
        progress: crate::rpc::ProgressNotification,
    ) -> BoxFuture<'a, io::Result<()>> {
        Box::pin(async move {
            self.0
                .notify(
                    WireMethod::DroneProgress,
                    serde_json::to_value(progress).map_err(io::Error::other)?,
                )
                .await
        })
    }
}

/// Run a durable outbox pump while the owning session remains Ready.
/// The caller supplies and updates the session's readiness and owns this future.
pub async fn flush_while_ready(
    outbox: &Mutex<Outbox>,
    transport: &dyn super::SubOutboxTransport,
    target: &str,
    mut ready: watch::Receiver<bool>,
    shutdown: CancellationToken,
) -> Result<(), noko_sqlitex::SqlitexError> {
    let mut timer = tokio::time::interval(std::time::Duration::from_secs(1));
    loop {
        if !*ready.borrow_and_update() {
            return Ok(());
        }
        tokio::select! {
            () = shutdown.cancelled() => return Ok(()),
            changed = ready.changed() => if changed.is_err() || !*ready.borrow_and_update() { return Ok(()); },
            _ = timer.tick() => {
                super::flush_sub_outbox(&mut *outbox.lock().await, transport, target, super::current_ms(), 64).await?;
            }
        }
    }
}
