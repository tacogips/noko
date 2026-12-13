//! Building blocks for the Main Bot send pipeline.
//!
//! These helpers fail closed when a requested topic, placement, or output is
//! unavailable. They accept only typed receipts when constructing handovers.
use std::path::Path;

use noko_tasks::{TaskStore, TopicConfig, TopicId, TopicKind};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::{
    ids::OutputRefId,
    launcher::{PlacementDecision, PlacementPort, PlacementRequest},
    output_ref::{AllowedTopics, OutputStore},
    receipt::DroneCompletionReceipt,
};

/// A failure while preparing a send operation.
#[derive(Debug, thiserror::Error)]
pub enum SendError {
    #[error(transparent)]
    Task(#[from] noko_tasks::TaskError),
    #[error(transparent)]
    Output(#[from] crate::output_ref::OutputError),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Router(#[from] crate::router::RouterError),
    #[error("send failed: {0}")]
    Other(String),
    #[error("topic not found")]
    TopicNotFound,
    #[error("follow-up output is unavailable or belongs to another topic")]
    FollowupDenied,
    #[error("no eligible execution node: {0}")]
    NoEligibleNode(String),
    #[error("placement did not honor the requested node")]
    PlacementMismatch,
}

fn archetype_backend(vendor: &str) -> Result<noko_workflow::instance::Backend, SendError> {
    use noko_workflow::instance::Backend;
    match vendor {
        "codex" => Ok(Backend::CodexAgent),
        "claude-code" => Ok(Backend::ClaudeCodeAgent),
        "cursor-acp" => Ok(Backend::CursorCliAgent),
        "kiro-acp" => Ok(Backend::KiroAcpAgent),
        "muse-acp" => Ok(Backend::MuseAcpAgent),
        "pi-rpc" => Ok(Backend::PiRpcAgent),
        "openai" => Ok(Backend::OpenAi),
        "anthropic" => Ok(Backend::Anthropic),
        "gemini" => Ok(Backend::Gemini),
        _ => Err(SendError::Other("unsupported archetype vendor".into())),
    }
}

#[cfg(test)]
mod archetype_backend_tests {
    #[test]
    fn muse_acp_vendor_maps_to_workflow_backend() {
        assert_eq!(
            super::archetype_backend("muse-acp").unwrap(),
            noko_workflow::instance::Backend::MuseAcpAgent
        );
        assert!(super::archetype_backend("unknown").is_err());
    }
}

/// Resolve an explicitly requested topic, a matching canonical Git root, or
/// the general topic. `git_root` is supplied by the caller's Git discovery.
pub fn resolve_topic(
    topics: &dyn TaskStore,
    explicit: Option<&TopicId>,
    git_root: Option<&Path>,
) -> Result<TopicConfig, SendError> {
    if let Some(id) = explicit {
        return topics.get_topic(id)?.ok_or(SendError::TopicNotFound);
    }
    if let Some(root) = git_root {
        let canonical_root = root.canonicalize()?;
        for topic in topics.list_topics()? {
            if let TopicKind::GitRepo { root_path, .. } = &topic.kind
                && root_path.canonicalize().is_ok_and(|p| p == canonical_root)
            {
                return Ok(topic);
            }
        }
    }
    let general = TopicId::new("topic:general")?;
    topics.get_topic(&general)?.ok_or(SendError::TopicNotFound)
}

/// Resolve all follow-up references against the selected topic as one set.
pub fn authorize_followups(
    outputs: &OutputStore,
    topic: &TopicId,
    refs: &[OutputRefId],
) -> Result<Vec<OutputRefId>, SendError> {
    let scope = AllowedTopics::Only(vec![topic.clone()]);
    outputs
        .authorize_followups(&scope, refs)?
        .map(|items| items.into_iter().map(|item| item.ref_id).collect())
        .ok_or(SendError::FollowupDenied)
}

/// Select a placement, independently checking that a pin or local constraint
/// was honored even if a placement provider returns an inconsistent result.
pub fn select_placement(
    port: &dyn PlacementPort,
    request: &PlacementRequest,
) -> Result<PlacementDecision, SendError> {
    let decision = port.place(request);
    match &decision {
        PlacementDecision::NoEligibleNode(reason) => {
            return Err(SendError::NoEligibleNode(reason.clone()));
        }
        PlacementDecision::Remote(_) if request.force_local => {
            return Err(SendError::PlacementMismatch);
        }
        PlacementDecision::Remote(node) if request.pin.as_ref().is_some_and(|pin| pin != node) => {
            return Err(SendError::PlacementMismatch);
        }
        PlacementDecision::Local if request.pin.is_some() && !request.force_local => {
            return Err(SendError::PlacementMismatch);
        }
        _ => {}
    }
    Ok(decision)
}

/// A decision that is safe to carry across session epochs.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub enum HandoverDecision {
    Dispatched { drone_id: crate::ids::DroneId },
    ApprovalRequired { proposal_id: crate::ids::ProposalId },
    ResearchHandedOff { thread_ref: crate::ids::ThreadRef },
}

/// Construct an epoch handover solely from typed receipts and decisions.
pub fn handover_digest(
    receipts: &[DroneCompletionReceipt],
    decisions: &[HandoverDecision],
) -> Value {
    serde_json::json!({
        "receipts": receipts.iter().rev().take(64).rev().collect::<Vec<_>>(),
        "decisions": decisions.iter().rev().take(64).rev().collect::<Vec<_>>()
    })
}

/// Estimate tokens conservatively from transcript bytes and check the epoch budget.
#[must_use]
pub fn epoch_should_rotate(transcript: &str, context_window_tokens: u64) -> bool {
    let bytes = u64::try_from(transcript.len()).unwrap_or(u64::MAX);
    let estimated_tokens = bytes.saturating_add(3) / 4;
    noko_bot::epochs::should_rotate(estimated_tokens, context_window_tokens)
}

/// A send request. The caller supplies the Git root discovered for `cwd`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SendInstruction {
    pub instruction: String,
    pub topic: Option<TopicId>,
    pub git_root: Option<std::path::PathBuf>,
    pub cwd: Option<std::path::PathBuf>,
    pub workflow_hint: Option<String>,
    pub followup_of: Vec<crate::ids::DroneId>,
    pub params: Value,
    pub force_local: bool,
    pub pin: Option<String>,
}

/// A send operation's immediate result; the output is available after receipt.
#[derive(Debug, Clone)]
pub enum SendOutcome {
    DroneDispatched {
        drone_id: crate::ids::DroneId,
        topic: TopicId,
        placement: PlacementDecision,
        output_ref: Option<OutputRefId>,
    },
    ResearchHandedOff {
        thread_ref: crate::ids::ThreadRef,
        topic: TopicId,
    },
    ApprovalRequired {
        proposal_id: crate::ids::ProposalId,
        preview: Value,
    },
}

/// Dependencies owned by the hosting process for one Main Bot.
pub struct MainBot<'a> {
    pub topics: &'a dyn TaskStore,
    pub router: &'a crate::router::RoutingQueue,
    pub turns: &'a dyn crate::launcher::TurnRunner,
    pub pending: std::collections::HashMap<crate::ids::ProposalId, PendingLaunch>,
    pub catalog: &'a dyn crate::launcher::WorkflowCatalogPort,
    pub research: &'a crate::research::ResearchEngine<'a>,
    pub outputs: &'a OutputStore,
    pub drones: &'a crate::state::DroneStore,
    pub placement: &'a dyn PlacementPort,
    pub worktrees: Option<&'a crate::worktree::WorktreeManager>,
    pub worktree_root: Option<&'a Path>,
    pub git: &'a GitMetadata,
    pub supervisor: &'a mut crate::monitor::DroneSupervisor,
    pub approval: &'a mut crate::approval::ApprovalAuthority<'a>,
    pub persona: &'a crate::persona::Persona,
    pub host_policy: noko_tasks::TopicSandboxCeiling,
    pub workflow_policy: noko_tasks::TopicSandboxCeiling,
    pub memory: &'a mut noko_bot::memory::SqliteMemoryStore,
    pub epochs: &'a mut noko_bot::epochs::SqliteEpochStore,
    pub receipts: &'a [DroneCompletionReceipt],
    pub activity: &'a noko_bot::activity::SqliteActivityStore,
    pub bot_id: noko_bot::ids::BotId,
    pub epoch: noko_bot::ids::EpochNo,
}

/// Continuation data persisted until approval resolves.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PendingLaunch {
    pub request: SendInstruction,
    pub route: Option<crate::archetypes::RouteDecision>,
    pub plan: crate::caps::ResolvedLaunchPlan,
    pub topic: TopicConfig,
}

impl MainBot<'_> {
    /// Resolve and execute an instruction, returning when it has been handed off,
    /// submitted for approval, or dispatched.
    pub async fn send(&mut self, request: SendInstruction) -> Result<SendOutcome, SendError> {
        let drone_id = crate::ids::DroneId::try_from(uuid::Uuid::now_v7())
            .map_err(|e| SendError::Other(e.to_string()))?;
        self.send_with_drone_id(request, drone_id).await
    }

    /// Dispatch using a durable identity chosen by the inbox host.
    pub async fn send_with_drone_id(
        &mut self,
        request: SendInstruction,
        drone_id: crate::ids::DroneId,
    ) -> Result<SendOutcome, SendError> {
        if let Some(record) = self
            .drones
            .get(drone_id)
            .map_err(|e| SendError::Other(e.to_string()))?
        {
            let placement = match record.placement {
                crate::state::Placement::Local => PlacementDecision::Local,
                crate::state::Placement::Remote { env_id } => PlacementDecision::Remote(env_id),
            };
            return Ok(SendOutcome::DroneDispatched {
                drone_id,
                topic: record.topic,
                placement,
                output_ref: record.output_ref,
            });
        }
        if let Some(proposal_id) = self
            .approval
            .proposal_for_dispatch(drone_id)
            .map_err(|e| SendError::Other(e.to_string()))?
        {
            let proposal = self
                .approval
                .proposal(proposal_id)
                .map_err(|e| SendError::Other(e.to_string()))?;
            return Ok(SendOutcome::ApprovalRequired {
                proposal_id,
                preview: proposal.preview_json,
            });
        }
        if let Some(thread_ref) = self
            .research
            .threads
            .handoff_for_dispatch(drone_id)
            .map_err(|e| SendError::Other(e.to_string()))?
        {
            let thread = self
                .research
                .threads
                .get(thread_ref)
                .map_err(|e| SendError::Other(e.to_string()))?
                .ok_or_else(|| SendError::Other("handoff thread missing".into()))?;
            return Ok(SendOutcome::ResearchHandedOff {
                thread_ref,
                topic: thread.topic,
            });
        }
        use crate::{
            approval::{ApprovalDecision, PersonaApprovalFlags},
            archetypes::RouteKind,
            caps::{
                Executor, LaunchDigest, LaunchInputs, ResolvedLaunchPlan, WorkspaceSnapshot,
                can_execute_launch,
            },
            launcher::PlacementRequest,
            resolver::{self, ResolveRequest},
        };
        let discovered = if request.topic.is_none() && request.git_root.is_none() {
            match &request.cwd {
                Some(cwd) => self.git.root(cwd).await?,
                None => None,
            }
        } else {
            None
        };
        let topic = resolve_topic(
            self.topics,
            request.topic.as_ref(),
            request.git_root.as_deref().or(discovered.as_deref()),
        )?;
        let route = if request.workflow_hint.is_none() {
            let partition = topic
                .memory_id
                .parse()
                .map_err(|e: noko_bot::ids::InvalidId| SendError::Other(e.to_string()))?;
            let memory = self
                .memory
                .render_prompt(&partition)
                .map_err(|e| SendError::Other(e.to_string()))?;
            let input = crate::router::build_route_input(
                &request.instruction,
                &memory,
                &topic.id,
                self.receipts,
                &self.catalog.list(),
            )?;
            Some(self.router.route(topic.id.clone(), input).await?)
        } else {
            None
        };
        if route
            .as_ref()
            .is_some_and(|route| route.kind == RouteKind::Question)
        {
            let thread_ref = self
                .research
                .threads
                .create_handoff(drone_id, &topic.id, &request.instruction)
                .map_err(|e| SendError::Other(e.to_string()))?;
            return Ok(SendOutcome::ResearchHandedOff {
                thread_ref,
                topic: topic.id,
            });
        }
        let resolve = |generated| {
            resolver::resolve(ResolveRequest {
                topic: topic.clone(),
                workflow_hint: request.workflow_hint.clone(),
                route: route.clone(),
                persona_allow_generation: self.persona.allow_generation,
                catalog: self.catalog,
                generated,
            })
        };
        let workflow = match resolve(None) {
            Ok(workflow) => workflow,
            Err(_error)
                if route.as_ref().is_some_and(|r| r.generate) && self.persona.allow_generation =>
            {
                let timeout = std::time::Duration::from_secs(self.persona.router_timeout_s);
                let turn = crate::launcher::StructuredTurn {
                    kind: crate::launcher::TurnKind::GenerateWorkflow,
                    topic: topic.id.clone(),
                    input: serde_json::json!({"instruction": request.instruction}),
                    timeout,
                };
                let generated = tokio::time::timeout(timeout, self.turns.run_structured(turn))
                    .await
                    .map_err(|_| SendError::Other("workflow generation timed out".into()))?
                    .map_err(|e| SendError::Other(e.to_string()))?;
                resolve(Some(generated)).map_err(SendError::Other)?
            }
            Err(error) => return Err(SendError::Other(error)),
        };
        let payloads = if workflow.origin == crate::caps::WorkflowOrigin::Archetype {
            let kind = route
                .as_ref()
                .and_then(|r| r.archetype)
                .ok_or_else(|| SendError::Other("archetype route missing".into()))?;
            let vendor = archetype_backend(&self.persona.default_vendor)?;
            crate::archetypes::Archetypes::load()
                .and_then(|a| a.bind(kind, vendor, &self.persona.default_model))
                .map_err(SendError::Other)?
                .payloads
        } else {
            Default::default()
        };
        let mut followup_drones = request.followup_of.clone();
        if let Some(route) = route.clone() {
            for id in route.followup_of {
                if !followup_drones.contains(&id) {
                    followup_drones.push(id);
                }
            }
        }
        if followup_drones.len() > 8 {
            return Err(SendError::FollowupDenied);
        }
        let mut refs = Vec::new();
        for id in followup_drones {
            let record = self
                .drones
                .get(id)
                .map_err(|e| SendError::Other(e.to_string()))?
                .ok_or(SendError::FollowupDenied)?;
            if record.topic != topic.id {
                return Err(SendError::FollowupDenied);
            }
            refs.push(record.output_ref.ok_or(SendError::FollowupDenied)?);
        }
        let previous_outputs = authorize_followups(self.outputs, &topic.id, &refs)?;
        let placement = select_placement(
            self.placement,
            &PlacementRequest {
                drone_id,
                topic: topic.clone(),
                required_tags: vec![],
                required_capabilities: vec![],
                required_vendors: vec![],
                local_vendors: vec![],
                local_capabilities: vec![],
                lightweight: !workflow.caps.is_mutating(),
                pin: request.pin.clone(),
                force_local: request.force_local,
                exclude: vec![],
            },
        )?;
        let executor = match &placement {
            PlacementDecision::Local => Executor::Local,
            PlacementDecision::Remote(node) => Executor::Remote(node.clone()),
            PlacementDecision::NoEligibleNode(_) => return Err(SendError::PlacementMismatch),
        };
        let workspace = match (&topic.kind, &executor, workflow.caps.is_mutating()) {
            (TopicKind::GitRepo { root_path, .. }, Executor::Local, true) => {
                if self.worktrees.is_none() {
                    return Err(SendError::Other("worktree manager unavailable".into()));
                }
                let base_commit = self.git.head(root_path).await?;
                let root = self
                    .worktree_root
                    .ok_or_else(|| SendError::Other("worktree root unavailable".into()))?
                    .canonicalize()?;
                WorkspaceSnapshot::Worktree {
                    path: root
                        .join(&topic.id.as_str()[6..])
                        .join(drone_id.to_string()),
                    branch: format!("noko/drone-{drone_id}"),
                    base_commit,
                }
            }
            (
                TopicKind::GitRepo {
                    root_path,
                    sync_mode,
                    ..
                },
                Executor::Remote(_),
                _,
            ) => {
                if *sync_mode == noko_tasks::WorkspaceSyncMode::GitRemoteRef {
                    return Err(SendError::Other("unsupported remote workspace mode".into()));
                }
                WorkspaceSnapshot::Remote {
                    mode: *sync_mode,
                    base_commit: self.git.head(root_path).await?,
                }
            }
            (TopicKind::GitRepo { root_path, .. }, _, _) => WorkspaceSnapshot::Local {
                root: root_path.canonicalize()?,
            },
            (
                TopicKind::Project {
                    root_path: Some(root),
                },
                _,
                _,
            ) => WorkspaceSnapshot::Local {
                root: root.canonicalize()?,
            },
            _ => WorkspaceSnapshot::None,
        };
        let effective_policy = resolver::effective_policy(
            &topic.sandbox_ceiling,
            &self.workflow_policy,
            &self.host_policy,
        );
        // Backend executable binding is not yet exposed to this layer. Fail closed
        // when an executable policy cannot be evaluated.
        let policy_satisfied = effective_policy.allowed_executables.is_none()
            && effective_policy.denied_executables.is_empty();
        let launch_params = serde_json::json!({"instruction": request.instruction, "params": request.params, "previous_outputs": previous_outputs});
        let digest = LaunchDigest::compute(&LaunchInputs {
            payloads: payloads.clone(),
            workflow_sha256: workflow.sha256.clone(),
            params: launch_params.clone(),
            workspace_snapshot: workspace.clone(),
            executor: executor.clone(),
            effective_policy: effective_policy.clone(),
        })
        .map_err(|e| SendError::Other(e.to_string()))?;
        let plan = ResolvedLaunchPlan {
            drone_id,
            attempt: 1_u64
                .try_into()
                .map_err(|e: crate::ids::InvalidId| SendError::Other(e.to_string()))?,
            topic: topic.id.clone(),
            origin: workflow.origin,
            payloads,
            definition: workflow.definition,
            definition_sha256: workflow.sha256,
            params: launch_params,
            caps: workflow.caps,
            static_valid: true,
            policy_satisfied,
            effective_policy,
            workspace,
            executor: executor.clone(),
            previous_outputs,
            digest,
        };
        let flags = PersonaApprovalFlags {
            auto_approve_registered_mutations: self.persona.auto_approve_registered_mutations,
            auto_approve_archetype_mutations: self.persona.auto_approve_archetype_mutations,
        };
        let continuation = PendingLaunch {
            request: request.clone(),
            route: route.clone(),
            plan: plan.clone(),
            topic: topic.clone(),
        };
        let token = match self
            .approval
            .evaluate_for_dispatch(&plan, &flags, &continuation)
            .map_err(|e| SendError::Other(e.to_string()))?
        {
            ApprovalDecision::NotRequired => None,
            ApprovalDecision::AutoIssued(token) => Some(token),
            ApprovalDecision::HumanRequired(proposal_id) => {
                let proposal = self
                    .approval
                    .proposal(proposal_id)
                    .map_err(|e| SendError::Other(e.to_string()))?;
                self.pending.insert(proposal_id, continuation);
                return Ok(SendOutcome::ApprovalRequired {
                    proposal_id,
                    preview: proposal.preview_json,
                });
            }
        };
        self.approval
            .verify_at_launch(&plan, token.as_ref())
            .map_err(|e| SendError::Other(e.to_string()))?;
        if !can_execute_launch(&plan, token.as_ref()) {
            return Err(SendError::Other("launch authorization denied".into()));
        }
        let workspace = self.materialize_workspace(&topic, &plan).await?;
        if let Err(error) = self.supervisor.spawn(plan, executor).await {
            if let (Some(manager), Some(info)) = (self.worktrees, workspace.as_ref()) {
                manager.discard(info).await.map_err(|cleanup| {
                    SendError::Other(format!(
                        "spawn failed: {error}; workspace cleanup failed: {cleanup}"
                    ))
                })?;
            }
            return Err(SendError::Other(error.to_string()));
        }
        self.activity
            .append(
                self.bot_id,
                self.epoch,
                noko_bot::activity::ActivityKind::DroneDispatched {
                    drone_id: drone_id.to_string(),
                },
                "",
            )
            .map_err(|e| SendError::Other(e.to_string()))?;
        Ok(SendOutcome::DroneDispatched {
            drone_id,
            topic: topic.id,
            placement,
            output_ref: None,
        })
    }
    async fn materialize_workspace(
        &self,
        topic: &TopicConfig,
        plan: &crate::caps::ResolvedLaunchPlan,
    ) -> Result<Option<crate::worktree::WorktreeInfo>, SendError> {
        if let (
            TopicKind::GitRepo { root_path, .. },
            crate::caps::WorkspaceSnapshot::Worktree {
                path,
                branch,
                base_commit,
            },
        ) = (&topic.kind, &plan.workspace)
        {
            let manager = self
                .worktrees
                .ok_or_else(|| SendError::Other("worktree manager unavailable".into()))?;
            let info = manager
                .create(&topic.id.as_str()[6..], root_path, plan.drone_id.into())
                .await
                .map_err(|e| SendError::Other(e.to_string()))?;
            if &info.path != path || &info.branch != branch || &info.base_commit != base_commit {
                manager
                    .finalize(&info)
                    .await
                    .map_err(|e| SendError::Other(e.to_string()))?;
                return Err(SendError::Other("worktree changed after approval".into()));
            }
            return Ok(Some(info));
        }
        Ok(None)
    }

    /// Re-resolve a pending launch and reject any content, policy, parameter,
    /// placement or follow-up drift before consuming its approval token.
    pub async fn continue_after_approval(
        &mut self,
        proposal_id: crate::ids::ProposalId,
        token: &crate::caps::ApprovalToken,
    ) -> Result<SendOutcome, SendError> {
        use crate::{
            caps::{Executor, LaunchDigest, LaunchInputs, can_execute_launch},
            resolver::{self, ResolveRequest},
        };
        let pending = match self.pending.get(&proposal_id).cloned() {
            Some(pending) => pending,
            None => self
                .approval
                .load_pending(proposal_id)
                .map_err(|e| SendError::Other(e.to_string()))?
                .ok_or_else(|| SendError::Other("pending launch is unavailable".into()))?,
        };
        let proposal = self
            .approval
            .proposal(proposal_id)
            .map_err(|e| SendError::Other(e.to_string()))?;
        if proposal.status != crate::approval::ProposalStatus::Approved
            || proposal.drone_id != pending.plan.drone_id
        {
            return Err(SendError::Other(
                "proposal is not approved for this launch".into(),
            ));
        }
        let topic = self
            .topics
            .get_topic(&pending.plan.topic)?
            .ok_or(SendError::TopicNotFound)?;
        if topic != pending.topic {
            self.approval
                .clear_pending(proposal_id)
                .map_err(|e| SendError::Other(e.to_string()))?;
            self.pending.remove(&proposal_id);
            return Err(SendError::Other("topic changed after approval".into()));
        }
        let workflow = resolver::resolve(ResolveRequest {
            topic: topic.clone(),
            workflow_hint: pending.request.workflow_hint.clone(),
            route: pending.route.clone(),
            persona_allow_generation: self.persona.allow_generation,
            catalog: self.catalog,
            generated: (pending.plan.origin == crate::caps::WorkflowOrigin::Generated)
                .then_some(pending.plan.definition.clone()),
        })
        .map_err(SendError::Other)?;
        if workflow.origin != pending.plan.origin {
            self.approval
                .clear_pending(proposal_id)
                .map_err(|e| SendError::Other(e.to_string()))?;
            self.pending.remove(&proposal_id);
            return Err(SendError::Other(
                "workflow origin changed after approval".into(),
            ));
        }
        let placement = select_placement(
            self.placement,
            &PlacementRequest {
                drone_id: pending.plan.drone_id,
                topic: topic.clone(),
                required_tags: vec![],
                required_capabilities: vec![],
                required_vendors: vec![],
                local_vendors: vec![],
                local_capabilities: vec![],
                lightweight: !workflow.caps.is_mutating(),
                pin: pending.request.pin.clone(),
                force_local: pending.request.force_local,
                exclude: vec![],
            },
        )?;
        let executor = match &placement {
            PlacementDecision::Local => Executor::Local,
            PlacementDecision::Remote(node) => Executor::Remote(node.clone()),
            PlacementDecision::NoEligibleNode(_) => return Err(SendError::PlacementMismatch),
        };
        let policy = resolver::effective_policy(
            &topic.sandbox_ceiling,
            &self.workflow_policy,
            &self.host_policy,
        );
        if policy.allowed_executables.is_some() || !policy.denied_executables.is_empty() {
            return Err(SendError::Other(
                "executable policy cannot be verified".into(),
            ));
        }
        let previous_outputs =
            authorize_followups(self.outputs, &topic.id, &pending.plan.previous_outputs)?;
        if let TopicKind::GitRepo { root_path, .. } = &topic.kind {
            let expected = match &pending.plan.workspace {
                crate::caps::WorkspaceSnapshot::Worktree { base_commit, .. }
                | crate::caps::WorkspaceSnapshot::Remote { base_commit, .. } => Some(base_commit),
                _ => None,
            };
            if let Some(expected) = expected
                && self.git.head(root_path).await? != *expected
            {
                self.approval
                    .clear_pending(proposal_id)
                    .map_err(|e| SendError::Other(e.to_string()))?;
                self.pending.remove(&proposal_id);
                return Err(SendError::Other(
                    "workspace base changed after approval".into(),
                ));
            }
        }
        let mut plan = pending.plan;
        plan.definition = workflow.definition;
        plan.definition_sha256 = workflow.sha256;
        plan.origin = workflow.origin;
        plan.caps = workflow.caps;
        plan.params = serde_json::json!({"instruction": pending.request.instruction, "params": pending.request.params, "previous_outputs": previous_outputs});
        plan.executor = executor.clone();
        plan.effective_policy = policy;
        plan.previous_outputs = previous_outputs;
        let current = LaunchDigest::compute(&LaunchInputs {
            payloads: plan.payloads.clone(),
            workflow_sha256: plan.definition_sha256.clone(),
            params: plan.params.clone(),
            workspace_snapshot: plan.workspace.clone(),
            executor: executor.clone(),
            effective_policy: plan.effective_policy.clone(),
        })
        .map_err(|e| SendError::Other(e.to_string()))?;
        if current != proposal.digest || current != plan.digest {
            self.approval
                .clear_pending(proposal_id)
                .map_err(|e| SendError::Other(e.to_string()))?;
            self.pending.remove(&proposal_id);
            return Err(SendError::Other("approval drift detected".into()));
        }
        self.approval
            .verify_at_launch(&plan, Some(token))
            .map_err(|e| SendError::Other(e.to_string()))?;
        if !can_execute_launch(&plan, Some(token)) {
            return Err(SendError::Other("launch authorization denied".into()));
        }
        let drone_id = plan.drone_id;
        let workspace = self.materialize_workspace(&topic, &plan).await?;
        if let Err(error) = self.supervisor.spawn(plan, executor).await {
            if let (Some(manager), Some(info)) = (self.worktrees, workspace.as_ref()) {
                manager.discard(info).await.map_err(|cleanup| {
                    SendError::Other(format!(
                        "spawn failed: {error}; workspace cleanup failed: {cleanup}"
                    ))
                })?;
            }
            return Err(SendError::Other(error.to_string()));
        }
        self.approval
            .clear_pending(proposal_id)
            .map_err(|e| SendError::Other(e.to_string()))?;
        self.pending.remove(&proposal_id);
        self.activity
            .append(
                self.bot_id,
                self.epoch,
                noko_bot::activity::ActivityKind::DroneDispatched {
                    drone_id: drone_id.to_string(),
                },
                "",
            )
            .map_err(|e| SendError::Other(e.to_string()))?;
        Ok(SendOutcome::DroneDispatched {
            drone_id,
            topic: topic.id,
            placement,
            output_ref: None,
        })
    }
    /// Persist newly completed typed receipts to the journal and topic memory.
    pub async fn collect_receipts(&mut self) -> Result<Vec<DroneCompletionReceipt>, SendError> {
        let receipts = self.supervisor.take_receipts().await;
        for receipt in &receipts {
            let encoded = receipt
                .to_bounded_json()
                .map_err(|e| SendError::Other(e.to_string()))?;
            let partition = format!("topic-{}", &receipt.topic.as_str()[6..])
                .parse()
                .map_err(|e: noko_bot::ids::InvalidId| SendError::Other(e.to_string()))?;
            let revision = self
                .memory
                .load(&partition)
                .map_err(|e| SendError::Other(e.to_string()))?;
            let mut memory = revision.memory;
            let id = format!("receipt-{}", receipt.drone_id);
            memory.history.retain(|entry| entry.id != id);
            memory.history.push(noko_bot::memory::MemoryEntry {
                id,
                text: encoded.clone(),
            });
            if memory.history.len() > 50 {
                memory.history.remove(0);
            }
            self.memory
                .save(
                    &partition,
                    revision.revision,
                    noko_bot::memory::Authority::External,
                    &memory,
                )
                .map_err(|e| SendError::Other(e.to_string()))?;
            self.activity
                .append(
                    self.bot_id,
                    self.epoch,
                    noko_bot::activity::ActivityKind::DroneReceipt {
                        drone_id: receipt.drone_id.to_string(),
                        status: format!("{:?}", receipt.status),
                    },
                    &encoded,
                )
                .map_err(|e| SendError::Other(e.to_string()))?;
        }
        Ok(receipts)
    }

    /// Rotate when the current transcript reaches the configured budget.
    /// Only typed receipts and decisions are included in the new handover.
    pub fn rotate_epoch_if_needed(
        &mut self,
        transcript: &str,
        receipts: &[DroneCompletionReceipt],
        decisions: &[HandoverDecision],
    ) -> Result<bool, SendError> {
        if !epoch_should_rotate(transcript, self.persona.context_window_tokens) {
            return Ok(false);
        }
        let mut handover = handover_digest(receipts, decisions);
        handover.sort_all_objects();
        let handover = handover.to_string();
        let receipt_json =
            serde_json::to_string(&receipts.iter().rev().take(64).rev().collect::<Vec<_>>())
                .map_err(|e| SendError::Other(e.to_string()))?;
        let epoch = self
            .epochs
            .rotate(
                self.bot_id,
                noko_bot::epochs::EpochReason::ContextBudget,
                &handover,
                &receipt_json,
            )
            .map_err(|e| SendError::Other(e.to_string()))?;
        self.epoch = epoch.epoch;
        Ok(true)
    }
}

/// Explicit Git executable and environment for metadata-only discovery.
pub struct GitMetadata {
    pub executable: std::path::PathBuf,
    pub environment: crate::worktree::EnvMap,
}
impl GitMetadata {
    async fn query(&self, cwd: &Path, argument: &str) -> Result<Option<String>, SendError> {
        use noko_clock::Clock;
        use noko_procrun::ProcessRunner;
        if !self.executable.is_absolute()
            || !self.environment.contains_key("PATH")
            || !self.environment.contains_key("HOME")
        {
            return Err(SendError::Other(
                "invalid Git metadata configuration".into(),
            ));
        }
        let mut spec = noko_procrun::CommandSpec::new(&self.executable);
        spec.args = vec![
            "-c".into(),
            "core.hooksPath=/dev/null".into(),
            "-c".into(),
            "core.fsmonitor=false".into(),
            "rev-parse".into(),
            argument.into(),
        ];
        spec.dir = Some(cwd.canonicalize()?);
        spec.inherit_env = false;
        spec.env = ["PATH", "HOME"]
            .iter()
            .map(|key| (key.to_string(), self.environment[*key].clone()))
            .collect();
        spec.env.extend([
            ("GIT_CONFIG_NOSYSTEM".into(), "1".into()),
            ("GIT_TERMINAL_PROMPT".into(), "0".into()),
            ("GIT_OPTIONAL_LOCKS".into(), "0".into()),
        ]);
        spec.deadline = Some(noko_clock::SystemClock.now() + std::time::Duration::from_secs(30));
        spec.output_limit = Some(8192);
        let output = noko_procrun::SystemProcessRunner
            .run(spec, tokio_util::sync::CancellationToken::new())
            .await
            .map_err(|e| SendError::Other(e.to_string()))?;
        if output.signaled || output.truncated {
            return Err(SendError::Other("Git metadata query failed".into()));
        }
        if output.exit_code != 0 {
            return Ok(None);
        }
        let value =
            String::from_utf8(output.stdout).map_err(|e| SendError::Other(e.to_string()))?;
        Ok(Some(value.trim_end_matches(['\r', '\n']).to_owned()))
    }
    /// Discover the root for a working directory, if it belongs to a Git repository.
    pub async fn root(&self, cwd: &Path) -> Result<Option<std::path::PathBuf>, SendError> {
        self.query(cwd, "--show-toplevel")
            .await?
            .map(|path| {
                std::path::PathBuf::from(path)
                    .canonicalize()
                    .map_err(SendError::from)
            })
            .transpose()
    }
    /// Resolve the current base commit for a repository.
    pub async fn head(&self, root: &Path) -> Result<String, SendError> {
        let hash = self
            .query(root, "HEAD")
            .await?
            .ok_or_else(|| SendError::Other("Git base commit unavailable".into()))?;
        if !matches!(hash.len(), 40 | 64) || !hash.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(SendError::Other("invalid Git base commit".into()));
        }
        Ok(hash)
    }
}
