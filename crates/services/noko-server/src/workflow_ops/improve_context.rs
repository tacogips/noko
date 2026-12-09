//! Read-only host handler. The caller must provide an admission-backed history reader.
use super::{WorkflowOpsGrant, digest};
use noko_plugin::invocation::ScopeSet;
use noko_registry::{definition::document::Document, mutable::MutableRegistry};
use noko_session::{AdapterError, PluginAuthoredContext, PluginExecutionIdentity, SessionSnapshot};
use noko_workflow::model::{NodeKind, WorkflowId};
use serde_json::{Map, Value, json};
use std::collections::BTreeSet;

const ID: &str = "noko/improve-workflow-context";

/// A source resolved by the host from the exact pinned registry revision.
pub(super) struct PinnedDefinition {
    origin: String,
    registry_digest: String,
    revision: String,
    document: Document,
}
pub(super) trait DefinitionReader {
    fn read(&self, grant: &WorkflowOpsGrant) -> Result<PinnedDefinition, AdapterError>;
}
pub(super) struct CatalogDefinitionReader<'a>(pub(super) &'a noko_registry::catalog::Catalog);
impl DefinitionReader for CatalogDefinitionReader<'_> {
    fn read(&self, grant: &WorkflowOpsGrant) -> Result<PinnedDefinition, AdapterError> {
        let pin = grant.pinned.as_ref().ok_or_else(unauthorized)?;
        let source = noko_workflow::model::WorkflowSourcePin {
            origin_id: pin.origin_id.clone(),
            mutable_registry_digest: pin.mutable_registry_digest.clone(),
            definition_revision: pin.definition_revision.clone(),
        };
        let document = self
            .0
            .open_pinned_definition(&source)
            .map_err(|_| invalid_source())?;
        Ok(PinnedDefinition {
            origin: source.origin_id,
            registry_digest: source.mutable_registry_digest,
            revision: source.definition_revision,
            document,
        })
    }
}
/// Registry's sealed snapshot validates origin, registry tree digest and raw revision together.
pub(super) struct RegistryDefinitionReader<'a> {
    pub(super) registry: &'a MutableRegistry,
    pub(super) active: &'a dyn Fn(&str) -> bool,
}
impl DefinitionReader for RegistryDefinitionReader<'_> {
    fn read(&self, grant: &WorkflowOpsGrant) -> Result<PinnedDefinition, AdapterError> {
        let pin = grant.pinned.as_ref().ok_or_else(unauthorized)?;
        let bundle = self
            .registry
            .open_pinned_for_execution(
                &pin.origin_id,
                &pin.mutable_registry_digest,
                &pin.definition_revision,
                &|id| (self.active)(id),
            )
            .map_err(|_| AdapterError("workflow context source invalid".into()))?;
        let document = Document::from_bundle(&bundle.bundle)
            .map_err(|_| AdapterError("workflow context source invalid".into()))?;
        Ok(PinnedDefinition {
            origin: bundle.origin_id,
            registry_digest: bundle.mutable_registry_digest,
            revision: bundle.definition_revision,
            document,
        })
    }
}
/// Each record must come from host-owned admission metadata, never workflow metadata.
pub(super) struct AdmittedSession {
    pub(super) owner: String,
    pub(super) origin: String,
    /// Derived from the immutable admission record.
    pub(super) pinned: bool,
    pub(super) snapshot: SessionSnapshot,
}
pub(super) trait HistoryReader {
    /// Return newest first, at most `limit` records for this owner and workflow.
    fn recent(
        &self,
        owner: &str,
        workflow: &WorkflowId,
        limit: usize,
    ) -> Result<Vec<AdmittedSession>, AdapterError>;
}
fn unauthorized() -> AdapterError {
    AdapterError("workflow operation unauthorized".into())
}
fn invalid_source() -> AdapterError {
    AdapterError("workflow context source invalid".into())
}
fn number(
    config: Option<&Map<String, Value>>,
    key: &str,
    default: u64,
    min: u64,
    max: u64,
) -> usize {
    config
        .and_then(|c| c.get(key))
        .and_then(Value::as_i64)
        .map_or(default, |n| n.max(0) as u64)
        .clamp(min, max) as usize
}
fn improvement_id(id: &str) -> bool {
    matches!(
        id,
        "noko/improve-workflow-context" | "noko/improve-workflow-apply"
    )
}
fn excluded(document: &Document, config: Option<&Map<String, Value>>) -> BTreeSet<String> {
    let mut result: BTreeSet<String> = config
        .and_then(|c| c.get("excludeNodeIds"))
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .map(str::to_owned)
        .collect();
    for node in document
        .runtime
        .workflow
        .nodes
        .iter()
        .chain(&document.runtime.workflow.node_registry)
    {
        let plugin = match &node.kind {
            NodeKind::Plugin(plugin) => Some(plugin),
            NodeKind::Registry(registry) => registry.plugin.as_ref(),
            _ => None,
        };
        if plugin.is_some_and(|p| improvement_id(p.plugin_id.as_str())) {
            result.insert(node.id.to_string());
        }
    }
    // Payloads can originate in node files or shared node references. Parse them
    // as `PluginId`, as dispatch does, so that exclusion cannot lag behind it.
    for (node_id, payload) in &document.runtime.node_payloads {
        let objects = [Some(payload), payload.get("plugin"), payload.get("addon")];
        let is_improvement = objects.into_iter().flatten().any(|object| {
            ["pluginId", "addonId", "name"].into_iter().any(|key| {
                object
                    .get(key)
                    .and_then(Value::as_str)
                    .and_then(|value| noko_workflow::model::PluginId::new(value).ok())
                    .is_some_and(|id| improvement_id(id.as_str()))
            })
        });
        if is_improvement {
            result.insert(node_id.to_string());
        }
    }
    result
}
fn revision(bytes: &[u8]) -> String {
    use std::fmt::Write;
    let mut result = String::with_capacity(64);
    for byte in ring::digest::digest(&ring::digest::SHA256, bytes).as_ref() {
        let _ = write!(result, "{byte:02x}");
    }
    result
}
/// Host-owned invocation data, independent of authored input.
pub(super) struct ContextInvocation<'a> {
    pub(super) grant: &'a WorkflowOpsGrant,
    pub(super) ceiling: &'a ScopeSet,
    pub(super) owner: &'a str,
    pub(super) workflow: &'a WorkflowId,
    pub(super) origin: Option<&'a str>,
    pub(super) identity: &'a PluginExecutionIdentity,
    pub(super) authored: PluginAuthoredContext<'a>,
}
/// This is intentionally not wired to dispatch until runtime supplies durable history authority.
pub(super) fn execute(
    reader: &dyn DefinitionReader,
    history: &dyn HistoryReader,
    invocation: ContextInvocation<'_>,
) -> Result<Value, AdapterError> {
    let ContextInvocation {
        grant,
        ceiling,
        owner,
        workflow,
        origin,
        identity,
        authored,
    } = invocation;
    if grant.owner != owner
        || &grant.workflow_id != workflow
        || !grant.allowed.contains(ID)
        || !ceiling.contains(ID)
    {
        return Err(unauthorized());
    }
    if authored.version.is_some_and(|version| version != "1") {
        return Err(AdapterError("unsupported workflow context version".into()));
    }
    let Some(pin) = &grant.pinned else {
        return Ok(json!({"status":"skipped", "reason":"oneTimeRun", "when":{"improvable":false}}));
    };
    if origin != Some(pin.origin_id.as_str()) {
        return Err(unauthorized());
    }
    let source = reader.read(grant)?;
    let raw = source
        .document
        .authored_files
        .get("workflow.json")
        .ok_or_else(invalid_source)?;
    if source.origin != pin.origin_id
        || source.registry_digest != pin.mutable_registry_digest
        || source.revision != pin.definition_revision
        || revision(raw.as_bytes()) != pin.definition_revision
        || source.document.runtime.workflow.id != *workflow
    {
        return Err(invalid_source());
    }
    // Revalidate even a host-supplied document before projecting it.
    let canonical = source
        .document
        .canonical_bytes()
        .map_err(|_| invalid_source())?;
    let document = Document::decode(&canonical).map_err(|_| invalid_source())?;
    let definition = document.authored_view().map_err(|_| invalid_source())?;
    let base_digest = document.digest().map_err(|_| invalid_source())?;
    let config = authored.config;
    let excluded = excluded(&document, config);
    let records = history.recent(owner, workflow, 100)?;
    if records.len() > 100 {
        return Err(AdapterError("workflow context history invalid".into()));
    }
    let previous = records.iter().find(|r| {
        r.owner == owner
            && r.pinned
            && r.origin == pin.origin_id
            && r.snapshot.workflow_id == *workflow
            && r.snapshot.status.is_terminal()
            && r.snapshot.session_id != identity.workflow_execution_id
    });
    let (run_digest, evidence) = previous.map_or((Value::Null, vec![]), |r| {
        digest::build(
            &r.snapshot,
            &excluded,
            number(config, "maxStepExecutions", 20, 1, 100),
            number(config, "maxFieldChars", 2000, 100, 20000),
        )
    });
    let guideline = config
        .and_then(|c| c.get("guideline"))
        .and_then(Value::as_str)
        .unwrap_or("");
    let payload = json!({"status":"ok", "reason":if previous.is_some() { Value::Null } else { json!("noPreviousRun") }, "workflowName":workflow.as_str(), "baseVersionId":pin.definition_revision, "baseRevision":pin.definition_revision, "originId":pin.origin_id, "baseDigest":base_digest, "definition":definition, "excludedNodeIds":excluded, "runDigest":run_digest, "evidence":evidence, "guideline":guideline, "when":{"improvable":previous.is_some()}});
    if serde_json::to_vec(&payload)
        .map_err(|_| invalid_source())?
        .len()
        > number(config, "maxContextBytes", 262144, 1, usize::MAX as u64)
    {
        return Err(AdapterError("context_too_large".into()));
    }
    Ok(payload)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::workflow_ops::PinnedWorkflow;
    use noko_registry::definition::document::Runtime;
    use noko_session::{ExecutionId, SessionId, SessionStatus};
    use std::{collections::BTreeMap, num::NonZeroU32};

    struct Catalog(Document);
    impl DefinitionReader for Catalog {
        fn read(&self, grant: &WorkflowOpsGrant) -> Result<PinnedDefinition, AdapterError> {
            let pin = grant.pinned.as_ref().ok_or_else(unauthorized)?;
            Ok(PinnedDefinition {
                origin: pin.origin_id.clone(),
                registry_digest: pin.mutable_registry_digest.clone(),
                revision: pin.definition_revision.clone(),
                document: self.0.clone(),
            })
        }
    }
    struct History(Vec<AdmittedSession>);
    impl HistoryReader for History {
        fn recent(
            &self,
            _: &str,
            _: &WorkflowId,
            limit: usize,
        ) -> Result<Vec<AdmittedSession>, AdapterError> {
            Ok(self
                .0
                .iter()
                .take(limit)
                .map(|r| AdmittedSession {
                    owner: r.owner.clone(),
                    origin: r.origin.clone(),
                    pinned: r.pinned,
                    snapshot: r.snapshot.clone(),
                })
                .collect())
        }
    }
    fn fixture() -> (Catalog, WorkflowOpsGrant, PluginExecutionIdentity) {
        let raw = r#"{"id":"example","nodes":[{"id":"context","kind":"plugin","pluginId":"noko/improve-workflow-context"}],"steps":[{"id":"step","nodeId":"context"}]}"#;
        let workflow = serde_json::from_str(raw).unwrap();
        let document = Document {
            format_version: 1,
            runtime: Runtime {
                workflow,
                node_payloads: Default::default(),
                package_manifest: None,
            },
            authored_files: BTreeMap::from([("workflow.json".into(), raw.into())]),
        };
        let grant = WorkflowOpsGrant {
            owner: "owner".into(),
            workflow_id: WorkflowId::new("example").unwrap(),
            pinned: Some(PinnedWorkflow {
                origin_id: "origin".into(),
                mutable_registry_digest: "tree".into(),
                definition_revision: revision(raw.as_bytes()),
            }),
            allowed: BTreeSet::from([ID.into()]),
            create: None,
            private: None,
            nested_depth_remaining: 0,
        };
        let identity = PluginExecutionIdentity {
            workflow_execution_id: SessionId::new("current").unwrap(),
            step_execution_id: ExecutionId::new("attempt").unwrap(),
            attempt: NonZeroU32::new(1).unwrap(),
            predecessors: vec![],
        };
        (Catalog(document), grant, identity)
    }
    fn snapshot(id: &str) -> SessionSnapshot {
        let time = chrono::Utc::now();
        SessionSnapshot {
            session_id: SessionId::new(id).unwrap(),
            root_session_id: SessionId::new(id).unwrap(),
            parent_session_id: None,
            workflow_id: WorkflowId::new("example").unwrap(),
            status: SessionStatus::Failed,
            failure_kind: None,
            current_step_id: None,
            created_at: time,
            updated_at: time,
            executions: vec![],
            messages: vec![],
            variables: Value::Null,
            recovery_lineage: None,
            metadata: Value::Null,
        }
    }
    #[test]
    fn exact_source_and_admitted_origin_are_required() {
        let (catalog, mut grant, identity) = fixture();
        let ceiling = ScopeSet::new([ID]).unwrap();
        let history = History(vec![
            AdmittedSession {
                owner: "owner".into(),
                origin: "origin".into(),
                pinned: false,
                snapshot: snapshot("unpinned"),
            },
            AdmittedSession {
                owner: "owner".into(),
                origin: "foreign".into(),
                pinned: true,
                snapshot: snapshot("foreign"),
            },
            AdmittedSession {
                owner: "owner".into(),
                origin: "origin".into(),
                pinned: true,
                snapshot: snapshot("previous"),
            },
        ]);
        let call = |g: &WorkflowOpsGrant, origin| {
            execute(
                &catalog,
                &history,
                ContextInvocation {
                    grant: g,
                    ceiling: &ceiling,
                    owner: "owner",
                    workflow: &g.workflow_id,
                    origin,
                    identity: &identity,
                    authored: PluginAuthoredContext::default(),
                },
            )
        };
        let result = call(&grant, Some("origin")).unwrap();
        assert_eq!(result["runDigest"]["sessionId"], "previous");
        assert_eq!(result["excludedNodeIds"], json!(["context"]));
        assert!(call(&grant, Some("foreign")).is_err());
        grant.pinned.as_mut().unwrap().definition_revision = "wrong".into();
        assert!(call(&grant, Some("origin")).is_err());
        grant.pinned = None;
        assert_eq!(call(&grant, None).unwrap()["reason"], "oneTimeRun");
    }
    #[test]
    fn external_payload_improvement_nodes_are_excluded() {
        use noko_workflow::model::NodeId;
        let (mut catalog, _, _) = fixture();
        catalog.0.runtime.node_payloads.insert(
            NodeId::new("file-node").unwrap(),
            json!({"nodeType":"plugin", "addonId":"noko/improve-workflow-apply"}),
        );
        catalog.0.runtime.node_payloads.insert(
            NodeId::new("shared-node").unwrap(),
            json!({"addon":{"name":"noko/improve-workflow-context"}}),
        );
        catalog.0.runtime.node_payloads.insert(
            NodeId::new("ordinary").unwrap(),
            json!({"nodeType":"agent"}),
        );
        assert_eq!(
            excluded(&catalog.0, None),
            BTreeSet::from(["context".into(), "file-node".into(), "shared-node".into()])
        );
        for name in ["improve-workflow-context", "improve-workflow-apply"] {
            assert!(improvement_id(&format!("noko/{name}")));
            for namespace in ["riela", "vemna"] {
                assert!(!improvement_id(&format!("{namespace}/{name}")));
            }
        }
    }
    #[test]
    fn no_previous_and_size_limit() {
        let (catalog, grant, identity) = fixture();
        let ceiling = ScopeSet::new([ID]).unwrap();
        let history = History(vec![]);
        let default = execute(
            &catalog,
            &history,
            ContextInvocation {
                grant: &grant,
                ceiling: &ceiling,
                owner: "owner",
                workflow: &grant.workflow_id,
                origin: Some("origin"),
                identity: &identity,
                authored: PluginAuthoredContext::default(),
            },
        )
        .unwrap();
        assert_eq!(default["reason"], "noPreviousRun");
        let config = Map::from_iter([("maxContextBytes".into(), json!(1))]);
        assert_eq!(
            execute(
                &catalog,
                &history,
                ContextInvocation {
                    grant: &grant,
                    ceiling: &ceiling,
                    owner: "owner",
                    workflow: &grant.workflow_id,
                    origin: Some("origin"),
                    identity: &identity,
                    authored: PluginAuthoredContext {
                        version: None,
                        config: Some(&config)
                    }
                }
            )
            .unwrap_err()
            .0,
            "context_too_large"
        );
    }
    #[cfg(unix)]
    #[test]
    fn registry_reader_reopens_only_exact_sealed_snapshot() {
        use std::{fs, os::unix::fs::PermissionsExt};
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let registry_path = base.join("registry");
        let state = registry_path.join(".registry-state");
        fs::create_dir_all(state.join("locks")).unwrap();
        fs::create_dir_all(state.join("transactions")).unwrap();
        fs::set_permissions(&state, fs::Permissions::from_mode(0o700)).unwrap();
        fs::create_dir(registry_path.join("example")).unwrap();
        let (catalog, mut grant, _) = fixture();
        let raw = &catalog.0.authored_files["workflow.json"];
        fs::write(registry_path.join("example/workflow.json"), raw).unwrap();
        let registry = MutableRegistry::new(registry_path, base);
        let opened = registry.open("example", &|_| true).unwrap();
        grant.pinned = Some(PinnedWorkflow {
            origin_id: opened.origin_id,
            mutable_registry_digest: opened.mutable_registry_digest,
            definition_revision: opened.definition_revision,
        });
        let reader = RegistryDefinitionReader {
            registry: &registry,
            active: &|_| true,
        };
        let source = reader.read(&grant).unwrap();
        assert_eq!(source.document.authored_files["workflow.json"], *raw);
        for field in 0..3 {
            let mut altered = grant.clone();
            let pin = altered.pinned.as_mut().unwrap();
            match field {
                0 => pin.origin_id = "foreign".into(),
                1 => pin.mutable_registry_digest = "wrong".into(),
                _ => pin.definition_revision = "wrong".into(),
            }
            assert!(reader.read(&altered).is_err());
        }
    }
}
