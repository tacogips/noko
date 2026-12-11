//! Host-provisioned commit authority bound to catalog and durable admission.
use noko_adapter::{
    git_commit_host::{GitCommitAuthority, GitCommitHost},
    workflow_plugin::owned::GitCommitPort,
};
use noko_session::{
    ExecutionStatus, GitAttemptRecord, PluginAuthoredContext, PluginDispatchContext,
    PluginExecutionRequest, SessionStatus,
};
use noko_workflow::model::{NodeKind, WorkflowSourcePin};
use std::sync::Arc;

/// Explicit host-supplied commit resources and the exact catalog revision.
/// The resource host's authority is replaced by the server's durable verifier.
#[derive(Clone)]
pub struct GitCommitGrant {
    pub resources: Arc<GitCommitHost>,
    pub source: WorkflowSourcePin,
}

pub(super) struct Authority {
    pub(super) owner: String,
    pub(super) workflow: noko_workflow::validate::ValidatedWorkflow,
    /// The pinned catalog revision of a registry grant. `None` is an operator's
    /// local grant, whose workflow is the one this process validated.
    pub(super) pinned: Option<(WorkflowSourcePin, Arc<noko_registry::catalog::Catalog>)>,
    pub(super) store: Arc<noko_store_sqlite::SqliteStore>,
    /// Claim generation seen at authorization, so a fence-and-replace before the
    /// mutation is detected by `recheck_before_mutation`.
    pub(super) authorized_claims: ClaimFence,
}

/// The claim generation authorized per session and execution.
#[derive(Default)]
pub(super) struct ClaimFence {
    seen: std::sync::Mutex<std::collections::HashMap<String, Option<String>>>,
}
impl ClaimFence {
    fn key(record: &GitAttemptRecord) -> String {
        format!(
            "{}/{}",
            record.binding.session_id.as_str(),
            record.binding.execution_id.as_str()
        )
    }
    fn current(
        store: &noko_store_sqlite::SqliteStore,
        owner: &str,
        record: &GitAttemptRecord,
    ) -> Option<Option<String>> {
        let id = noko_session::SessionId::new(record.binding.session_id.as_str()).ok()?;
        store.active_claim_generation(&id, owner).ok()
    }
    pub(super) fn remember(
        &self,
        store: &noko_store_sqlite::SqliteStore,
        owner: &str,
        record: &GitAttemptRecord,
    ) {
        if let Some(generation) = Self::current(store, owner, record)
            && let Ok(mut seen) = self.seen.lock()
        {
            seen.insert(Self::key(record), generation);
        }
    }
    /// True only while the very claim generation seen at authorization still executes.
    pub(super) fn unchanged(
        &self,
        store: &noko_store_sqlite::SqliteStore,
        owner: &str,
        record: &GitAttemptRecord,
    ) -> bool {
        let authorized = self
            .seen
            .lock()
            .ok()
            .and_then(|seen| seen.get(&Self::key(record)).cloned());
        matches!(
            (authorized, Self::current(store, owner, record)),
            (Some(authorized), Some(current)) if authorized == current
        )
    }
}
impl Authority {
    fn authorize_route(
        &self,
        request: &PluginExecutionRequest,
        context: PluginDispatchContext<'_>,
        authored: PluginAuthoredContext<'_>,
        record: &GitAttemptRecord,
        route: &str,
    ) -> bool {
        let Some(identity) = context.execution_identity else {
            return false;
        };
        if context.workflow_id != &self.workflow.definition.authored().id
            || request.operation_id
                != noko_runner::dispatch::plugin::operation_id(
                    identity.workflow_execution_id.as_str(),
                    identity.step_execution_id.as_str(),
                )
        {
            return false;
        }
        if let Some((source, catalog)) = &self.pinned {
            let Ok(document) = catalog.open_pinned_definition(source) else {
                return false;
            };
            if &document.runtime.workflow != self.workflow.definition.authored() {
                return false;
            }
        }
        let authored_workflow = self.workflow.definition.authored();
        let Some(step) = self
            .workflow
            .steps
            .iter()
            .find(|step| &step.step.id == context.step_id)
        else {
            return false;
        };
        if step.step.node_id.as_str() != record.binding.node_id
            || !matches!(&step.plugin_target, Some(noko_workflow::plugin::AuthorizedPluginTarget::BuiltIn { canonical_id }) if canonical_id.as_str() == route)
        {
            return false;
        }
        let mut nodes = authored_workflow
            .nodes
            .iter()
            .chain(&authored_workflow.node_registry)
            .filter(|node| node.id == step.step.node_id);
        let Some(node) = nodes.next() else {
            return false;
        };
        if nodes.next().is_some() {
            return false;
        }
        let plugin = match &node.kind {
            NodeKind::Plugin(plugin) => Some(plugin),
            NodeKind::Registry(registry) => registry.plugin.as_ref(),
            _ => None,
        };
        let Some(plugin) = plugin else {
            return false;
        };
        if plugin.attributes.get("version").map(|value| value.as_str())
            != authored.version.map(Some)
            || plugin
                .attributes
                .get("config")
                .map(|value| value.as_object())
                != authored.config.map(Some)
        {
            return false;
        }
        let Ok(Some(loaded)) = self
            .store
            .load_owned_snapshot_with_admission(&identity.workflow_execution_id, &self.owner)
        else {
            return false;
        };
        let Some(admission) = loaded.admission.as_ref() else {
            return false;
        };
        if let Some((source, _)) = &self.pinned {
            let expected = serde_json::json!({"originId": source.origin_id, "mutableRegistryDigest": source.mutable_registry_digest, "definitionRevision": source.definition_revision});
            if admission.get("version").and_then(|value| value.as_u64()) != Some(3)
                || admission.get("workflowSource") != Some(&expected)
            {
                return false;
            }
        }
        let snapshot = &loaded.snapshot;
        if snapshot.workflow_id != self.workflow.definition.authored().id
            || snapshot.status != SessionStatus::Running
            || snapshot.root_session_id != snapshot.session_id
            || snapshot.parent_session_id.is_some()
            || snapshot.recovery_lineage.is_some()
            || snapshot.current_step_id.as_ref() != Some(context.step_id)
            || !snapshot.executions.last().is_some_and(|step| {
                step.execution_id == identity.step_execution_id
                    && step.step_id == *context.step_id
                    && step.node_id.as_str() == record.binding.node_id
                    && step.attempt == identity.attempt.get()
                    && step.status == ExecutionStatus::Running
            })
        {
            return false;
        }
        let mut durable = record.clone();
        if route != "noko/git-commit" {
            durable.commit_predecessor = None;
        }
        let authorized = self
            .store
            .staged_git_attempt(&record.binding, &self.owner)
            .is_ok_and(|persisted| persisted == durable);
        if authorized {
            self.authorized_claims
                .remember(&self.store, &self.owner, record);
        }
        authorized
    }
}

impl GitCommitAuthority for Authority {
    fn authorize(
        &self,
        request: &PluginExecutionRequest,
        context: PluginDispatchContext<'_>,
        authored: PluginAuthoredContext<'_>,
        record: &GitAttemptRecord,
    ) -> bool {
        self.authorize_route(request, context, authored, record, "noko/git-commit")
    }

    fn recheck_before_mutation(&self, record: &GitAttemptRecord) -> bool {
        // A fenced claim fails `staged_git_attempt` (check_dispatch_claim).
        // Bind the exact claim generation seen at authorization: a claim fenced and
        // re-adopted by a newer generation must not mutate the repository.
        let same_claim = self
            .authorized_claims
            .unchanged(&self.store, &self.owner, record);
        same_claim
            && self
                .store
                .staged_git_attempt(&record.binding, &self.owner)
                .is_ok_and(|persisted| {
                    persisted.binding == record.binding
                        && persisted.chain_id == record.chain_id
                        && persisted.ordinal == record.ordinal
                })
    }
}

impl noko_adapter::git_transport_port::GitTransportDispatchAuthority for Authority {
    fn recheck_before_mutation(&self, record: &GitAttemptRecord) -> bool {
        GitCommitAuthority::recheck_before_mutation(self, record)
    }

    fn authorize(
        &self,
        request: &PluginExecutionRequest,
        authored: PluginAuthoredContext<'_>,
        context: PluginDispatchContext<'_>,
        record: &GitAttemptRecord,
    ) -> bool {
        let route = match record.binding.route {
            noko_session::GitRoute::Push => "noko/git-push",
            noko_session::GitRoute::Publish => "noko/git-publish-branch",
            _ => return false,
        };
        if !self.authorize_route(request, context, authored, record, route) {
            return false;
        }
        let Ok(Some(loaded)) = self
            .store
            .load_owned_snapshot_with_admission(&record.binding.session_id, &self.owner)
        else {
            return false;
        };
        let snapshot = loaded.snapshot;
        let mut deliveries = snapshot.messages.iter().filter(|message| {
            message.to_step_id == *context.step_id
                && message.lifecycle_status == noko_session::MessageLifecycleStatus::Delivered
        });
        let Some(delivery) = deliveries.next() else {
            return false;
        };
        if deliveries.next().is_some()
            || delivery.delivery_kind != noko_session::MessageDeliveryKind::Direct
        {
            return false;
        }
        let mut sources = snapshot.executions.iter().filter(|execution| {
            execution.execution_id == delivery.source_step_execution_id
                && execution.step_id == delivery.from_step_id
        });
        let Some(source) = sources.next() else {
            return false;
        };
        if sources.next().is_some() {
            return false;
        }
        let Ok(claim_generation) = self
            .store
            .active_claim_generation(&record.binding.session_id, &self.owner)
        else {
            return false;
        };
        let predecessor = noko_session::GitCommitPredecessorRequest {
            transport: record.binding.clone(),
            claim_generation,
            commit_step_id: source.step_id.to_string(),
            commit_node_id: source.node_id.to_string(),
            commit_execution_id: source.execution_id.clone(),
            communication_id: delivery.communication_id.clone(),
        };
        self.store
            .git_commit_predecessor_receipt(&predecessor, &self.owner)
            .is_ok_and(|receipt| receipt.is_some() && receipt == record.commit_predecessor)
    }
}

/// Bind an explicitly provisioned transport to the exact owner and catalog source.
pub(super) fn bind_transport(
    grant: Option<&super::GitTransportGrant>,
    owner: Option<&str>,
    origin: &str,
    selected_origin: Option<&String>,
    workflow: &noko_workflow::validate::ValidatedWorkflow,
    catalog: Option<&Arc<noko_registry::catalog::Catalog>>,
    store: &Arc<noko_store_sqlite::SqliteStore>,
) -> Option<Arc<dyn noko_adapter::workflow_plugin::owned::GitTransportPort>> {
    let grant = grant?;
    let owner = owner?;
    let catalog = catalog?;
    let id = &workflow.definition.authored().id;
    if selected_origin.map(String::as_str) != Some(origin)
        || grant.source.origin_id != origin
        || grant.owner != owner
        || grant.workflow != id.as_str()
    {
        return None;
    }
    Some(Arc::new(
        noko_adapter::git_transport_port::SupervisedGitTransportPort {
            host: grant.host.clone(),
            grant: grant.repository.clone(),
            workflow: grant.workflow.clone(),
            authority: Arc::new(Authority {
                owner: owner.into(),
                workflow: workflow.clone(),
                pinned: Some((grant.source.clone(), catalog.clone())),
                store: store.clone(),
                authorized_claims: Default::default(),
            }),
        },
    ))
}

pub(super) fn bind(
    grant: Option<&GitCommitGrant>,
    owner: Option<&str>,
    origin: &str,
    selected_origin: Option<&String>,
    workflow: &noko_workflow::validate::ValidatedWorkflow,
    catalog: Option<&Arc<noko_registry::catalog::Catalog>>,
    store: &Arc<noko_store_sqlite::SqliteStore>,
) -> Option<Arc<dyn GitCommitPort>> {
    let id = &workflow.definition.authored().id;
    let grant = grant?;
    let owner = owner?;
    let catalog = catalog?;
    let host = &grant.resources;
    if selected_origin.map(String::as_str) != Some(origin)
        || grant.source.origin_id != origin
        || host.owner != owner
        || host.origin != origin
        || host.workflow != id.as_str()
        || !host.candidate.matches(
            owner,
            origin,
            id.as_str(),
            &host.repository,
            &host.common_dir,
        )
    {
        return None;
    }
    let authority = Authority {
        owner: owner.into(),
        workflow: workflow.clone(),
        pinned: Some((grant.source.clone(), catalog.clone())),
        store: store.clone(),
        authorized_claims: Default::default(),
    };
    Some(Arc::new(GitCommitHost {
        candidate: host.candidate.clone(),
        identity: host.identity.clone(),
        owner: host.owner.clone(),
        origin: host.origin.clone(),
        workflow: host.workflow.clone(),
        repository: host.repository.clone(),
        common_dir: host.common_dir.clone(),
        state_root: host.state_root.clone(),
        reserved: host.reserved.clone(),
        git: host.git.clone(),
        bridge: host.bridge.clone(),
        authority: Arc::new(authority),
    }))
}

#[cfg(test)]
mod claim_fence_tests {
    use super::*;
    use noko_session::{GitAttemptRequest, GitRoute};

    fn exec(store: &noko_store_sqlite::SqliteStore, sql: &'static str) {
        store
            .immediate_transaction(|tx| {
                tx.connection().execute(sql, []).unwrap();
                Ok(())
            })
            .unwrap();
    }

    #[test]
    fn a_claim_fenced_and_replaced_after_authorization_fails_the_recheck() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
        let store = noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&root).unwrap(),
        );
        let record = fence_record();
        exec(
            &store,
            "INSERT INTO workflow_session_claims VALUES('s','g1','owner','active','e')",
        );
        let fence = ClaimFence::default();
        fence.remember(&store, "owner", &record);
        assert!(fence.unchanged(&store, "owner", &record));
        exec(
            &store,
            "UPDATE workflow_session_claims SET phase='released' WHERE generation='g1'",
        );
        assert!(!fence.unchanged(&store, "owner", &record), "fenced claim");
        exec(
            &store,
            "INSERT INTO workflow_session_claims VALUES('s','g2','owner','active','e')",
        );
        assert!(
            !fence.unchanged(&store, "owner", &record),
            "a replacement generation re-adopting the execution must not inherit the authorization"
        );
        let fresh = ClaimFence::default();
        assert!(
            !fresh.unchanged(&store, "owner", &record),
            "never authorized"
        );
    }

    fn fence_record() -> GitAttemptRecord {
        GitAttemptRecord {
            binding: GitAttemptRequest {
                session_id: noko_session::SessionId::new("s").unwrap(),
                execution_id: noko_session::ExecutionId::new("e").unwrap(),
                workflow_id: "w".into(),
                step_id: "st".into(),
                node_id: "n".into(),
                route: GitRoute::Push,
                capability_digest: "d".into(),
            },
            chain_id: "c".into(),
            ordinal: 0,
            predecessors: vec![],
            commit_predecessor: None,
        }
    }
}
