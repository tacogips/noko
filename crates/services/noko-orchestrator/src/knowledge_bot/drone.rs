use crate::{
    archetypes::{ArchetypeKind, RouteDecision, RouteKind},
    caps::{
        Executor, LaunchDigest, LaunchInputs, ResolvedLaunchPlan, WorkflowOrigin,
        WorkspaceSnapshot, can_execute_launch,
    },
    ids::{DroneId, OutputRefId},
    launcher::{CatalogEntry, WorkflowCatalogPort},
    monitor::DroneSupervisor,
    output_ref::{AllowedTopics, OutputStore},
    receipt::DroneTerminalStatus,
    resolver::{self, ResolveRequest},
};
use noko_tasks::{TopicConfig, TopicSandboxCeiling};
use tokio::sync::Mutex;

struct EmptyCatalog;
impl WorkflowCatalogPort for EmptyCatalog {
    fn list(&self) -> Vec<CatalogEntry> {
        vec![]
    }
    fn load(&self, _: &str) -> Option<(serde_json::Value, String)> {
        None
    }
}
/// A supervisor owned exclusively by the research bot and its output reader.
pub struct ResearchDrones {
    supervisor: Mutex<DroneSupervisor>,
    outputs: OutputStore,
    host_ceiling: TopicSandboxCeiling,
    workflow_ceiling: TopicSandboxCeiling,
}
impl ResearchDrones {
    pub fn new(
        supervisor: DroneSupervisor,
        outputs: OutputStore,
        host_ceiling: TopicSandboxCeiling,
        workflow_ceiling: TopicSandboxCeiling,
    ) -> Self {
        Self {
            supervisor: Mutex::new(supervisor),
            outputs,
            host_ceiling,
            workflow_ceiling,
        }
    }
    pub async fn run(
        &self,
        mut config: TopicConfig,
        plan: &str,
        kind: ArchetypeKind,
    ) -> Result<(DroneId, OutputRefId, String), String> {
        config.preferred_workflows.clear();
        config.delegatable_tags.clear();
        let route = RouteDecision {
            kind: RouteKind::Question,
            archetype: Some(kind),
            workflow_hint: None,
            generate: false,
            followup_of: vec![],
            needs_mutation: false,
        };
        let workflow = resolver::resolve(ResolveRequest {
            topic: config.clone(),
            workflow_hint: None,
            route: Some(route),
            persona_allow_generation: false,
            catalog: &EmptyCatalog,
            generated: None,
        })?;
        if !matches!(kind, ArchetypeKind::ReadonlyQa | ArchetypeKind::WebResearch)
            || workflow.origin != WorkflowOrigin::Archetype
            || workflow.caps.is_mutating()
            || resolver::derive_caps(&workflow.definition).is_mutating()
        {
            return Err("research workflow has mutating capabilities".into());
        }
        let id: DroneId = uuid::Uuid::now_v7()
            .try_into()
            .map_err(|_| "invalid drone id")?;
        let params = serde_json::json!({"prompt":plan});
        let workspace = WorkspaceSnapshot::None;
        let executor = Executor::Local;
        // The backend executable is bound by the launcher, not by the workflow
        // definition. Until that binding is available here, executable lists
        // cannot be evaluated safely and must fail closed.
        let policy = resolver::effective_policy(
            &config.sandbox_ceiling,
            &self.workflow_ceiling,
            &self.host_ceiling,
        );
        let policy_satisfied =
            policy.allowed_executables.is_none() && policy.denied_executables.is_empty();
        if !policy_satisfied {
            return Err("research executable policy cannot be verified".into());
        }
        let digest = LaunchDigest::compute(&LaunchInputs {
            payloads: Default::default(),
            workflow_sha256: workflow.sha256.clone(),
            params: params.clone(),
            workspace_snapshot: workspace.clone(),
            executor: executor.clone(),
            effective_policy: policy.clone(),
        })
        .map_err(|e| e.to_string())?;
        let launch = ResolvedLaunchPlan {
            drone_id: id,
            attempt: 1_u64.try_into().map_err(|_| "invalid attempt")?,
            topic: config.id.clone(),
            origin: workflow.origin,
            payloads: Default::default(),
            definition: workflow.definition,
            definition_sha256: workflow.sha256,
            params,
            caps: workflow.caps,
            static_valid: true, // resolver::resolve validated this exact definition
            policy_satisfied,
            effective_policy: policy,
            workspace,
            executor: executor.clone(),
            previous_outputs: vec![],
            digest,
        };
        if !can_execute_launch(&launch, None) {
            return Err("research launch was not admitted".into());
        }
        let mut supervisor = self.supervisor.lock().await;
        if supervisor.active_count().await != 0 {
            return Err("research supervisor is busy".into());
        }
        supervisor
            .spawn(launch, executor)
            .await
            .map_err(|e| e.to_string())?;
        supervisor
            .join_next()
            .await
            .ok_or("missing monitor")?
            .map_err(|e| e.to_string())?;
        let receipts = supervisor.take_receipts().await;
        let receipt = receipts
            .into_iter()
            .find(|r| r.drone_id == id && r.topic == config.id)
            .ok_or("missing research receipt")?;
        if receipt.status != DroneTerminalStatus::Completed {
            return Err("research drone failed".into());
        }
        let scope = AllowedTopics::Only(vec![config.id]);
        if self
            .outputs
            .resolve_authorized(&scope, receipt.output_ref)
            .map_err(|e| e.to_string())?
            .is_none()
        {
            return Err("output is not authorized".into());
        }
        let bytes = self
            .outputs
            .read_range(receipt.output_ref, 0, 32 * 1024)
            .map_err(|e| e.to_string())?;
        Ok((
            id,
            receipt.output_ref,
            String::from_utf8_lossy(&bytes).into_owned(),
        ))
    }
}
