//! Local, session-derived review and publication of workflow improvements.
use super::{
    PinnedWorkflow, WorkflowOpsGrant, apply_authority, apply_dispatch,
    apply_provision::{self, ApplyHostResources, ApplyPortContext},
    improve_apply,
};
use noko_graphql::{Scope, execution::ExecutionPrincipal};
use noko_plugin::invocation::ScopeSet;
use noko_registry::catalog::Catalog;
use noko_session::{AdapterError, MessageDeliveryKind, MessageLifecycleStatus, SessionId};
use noko_store_sqlite::{
    SqliteStore,
    definition_apply::{DefinitionApplyIntent, DefinitionApplySettlement},
};
use noko_workflow::{
    model::{PluginId, WorkflowSourcePin},
    validate::PluginCatalog,
};
use serde_json::{Value, json};
use std::sync::Arc;
use tokio_util::sync::CancellationToken;

/// Local review or publication mode.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LocalApplyMode {
    Propose,
    Apply,
}
/// Arguments for a session-derived local change set.
pub struct LocalApplyRequest<'a> {
    pub source_session_id: &'a SessionId,
    pub mode: LocalApplyMode,
    pub change_set_id: Option<&'a str>,
    pub expected_digest: Option<&'a str>,
    pub proposal_id: Option<&'a str>,
    pub reason: Option<&'a str>,
}
/// Result of reviewing or publishing a change set.
#[derive(Debug)]
pub struct LocalApplyOutcome {
    pub status: String,
    pub reason: Option<String>,
    pub change_set_id: String,
    pub expected_digest: Option<String>,
    pub base_revision: String,
    pub proposal_id: String,
    pub replayed: bool,
}
/// Local apply failures.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LocalApplyError {
    Unauthorized,
    SessionNotFound,
    PinUnavailable,
    ChangeSetMismatch,
    ProposalMismatch,
    DigestMismatch,
    MissingApplyArguments,
}
impl std::fmt::Display for LocalApplyError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Unauthorized => "workflow operation unauthorized",
            Self::SessionNotFound => "source session not found",
            Self::PinUnavailable => "workflow source pin unavailable",
            Self::ChangeSetMismatch => "change set mismatch",
            Self::ProposalMismatch => "proposal mismatch",
            Self::DigestMismatch => "expected digest mismatch",
            Self::MissingApplyArguments => "missing apply arguments",
        })
    }
}
impl std::error::Error for LocalApplyError {}

/// Built-in validation catalog for local workflow improvement.
pub fn local_apply_plugins() -> PluginCatalog {
    PluginCatalog {
        allowed: crate::builtin_execution::LOCAL_DATA_BUILTINS
            .into_iter()
            .chain([
                "noko/improve-workflow-context",
                "noko/improve-workflow-apply",
            ])
            .filter_map(|id| PluginId::new(id).ok())
            .collect(),
    }
}
fn pin(admission: Option<&Value>) -> Option<WorkflowSourcePin> {
    let admission = admission?;
    if admission.get("version")?.as_u64()? != 3 {
        return None;
    }
    let source = admission.get("workflowSource")?.as_object()?;
    if source.len() != 3 {
        return None;
    }
    let get = |key| {
        source
            .get(key)?
            .as_str()
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
    };
    Some(WorkflowSourcePin {
        origin_id: get("originId")?,
        mutable_registry_digest: get("mutableRegistryDigest")?,
        definition_revision: get("definitionRevision")?,
    })
}
/// Review or publish a change derived from a completed local session.
pub fn apply_local(
    principal: &ExecutionPrincipal,
    resources: &Arc<ApplyHostResources>,
    catalog: &Arc<Catalog>,
    store: &SqliteStore,
    request: &LocalApplyRequest<'_>,
    cancel: &CancellationToken,
) -> Result<LocalApplyOutcome, LocalApplyError> {
    apply_local_impl(
        principal,
        resources,
        catalog,
        store,
        request,
        cancel,
        #[cfg(test)]
        &|_| {},
    )
}

fn apply_local_impl(
    principal: &ExecutionPrincipal,
    resources: &Arc<ApplyHostResources>,
    catalog: &Arc<Catalog>,
    store: &SqliteStore,
    request: &LocalApplyRequest<'_>,
    cancel: &CancellationToken,
    #[cfg(test)] fence_hook: &(dyn Fn(bool) + Send + Sync),
) -> Result<LocalApplyOutcome, LocalApplyError> {
    use LocalApplyError as E;
    if !principal.locally_trusted() || principal.scope() != Scope::Admin {
        return Err(E::Unauthorized);
    }
    let owner = principal.owner().map_err(|_| E::Unauthorized)?;
    let owner = owner.as_str();
    let loaded = store
        .load_owned_snapshot_with_admission(request.source_session_id, owner)
        .map_err(|_| E::SessionNotFound)?
        .ok_or(E::SessionNotFound)?;
    if loaded.workflow_name != resources.workflow.as_str()
        || loaded.snapshot.workflow_id != resources.workflow
    {
        return Err(E::Unauthorized);
    }
    let source = pin(loaded.admission.as_ref()).ok_or(E::PinUnavailable)?;
    if source.origin_id != resources.origin {
        return Err(E::PinUnavailable);
    }
    let grant = WorkflowOpsGrant {
        owner: owner.into(),
        workflow_id: resources.workflow.clone(),
        pinned: Some(PinnedWorkflow {
            origin_id: source.origin_id.clone(),
            mutable_registry_digest: source.mutable_registry_digest.clone(),
            definition_revision: source.definition_revision.clone(),
        }),
        allowed: ["noko/improve-workflow-apply".into()].into_iter().collect(),
        create: None,
        private: None,
        nested_depth_remaining: 0,
    };
    let ceiling = ScopeSet::new(["noko/improve-workflow-apply"]).map_err(|_| E::Unauthorized)?;
    let resources = apply_provision::provision(ApplyPortContext {
        resources: Some(resources),
        grant: Some(&grant),
        ceiling: &ceiling,
        owner: Some(owner),
        origin: &source.origin_id,
        catalog_origin: Some(&resources.origin),
        workflow: &resources.workflow,
        catalog: Some(catalog),
    })
    .ok_or(E::Unauthorized)?;
    let request_sha256 = apply_dispatch::value_hash(&json!({"changeSetId":request.change_set_id, "reason":request.reason, "messages":loaded.snapshot.messages, "executions":loaded.snapshot.executions})).map_err(|_| E::Unauthorized)?;
    if let Some(record) = store
        .definition_apply(request.source_session_id, owner)
        .map_err(|_| E::Unauthorized)?
    {
        let intent = &record.intent;
        let matching: Vec<_> = loaded
            .snapshot
            .messages
            .iter()
            .filter(|message| {
                message.to_step_id == intent.step_id
                    && message.lifecycle_status == MessageLifecycleStatus::Delivered
                    && message.delivery_kind == MessageDeliveryKind::Direct
            })
            .collect();
        if matching.len() != 1 {
            return Err(E::Unauthorized);
        }
        let proposer = matching[0].source_step_execution_id.to_string();
        let derived = format!(
            "cs-{}",
            &apply_dispatch::hash(
                &serde_json::to_vec(&json!([
                    request.source_session_id,
                    proposer,
                    intent.context_sha256,
                    intent.proposal_sha256,
                    source.definition_revision
                ]))
                .map_err(|_| E::Unauthorized)?
            )[..32]
        );
        if request.change_set_id.is_some_and(|id| id != derived) {
            return Err(E::ChangeSetMismatch);
        }
        if request.proposal_id.is_some_and(|id| id != proposer) {
            return Err(E::ProposalMismatch);
        }
        if request.mode == LocalApplyMode::Apply
            && (request.change_set_id.is_none()
                || request.expected_digest.is_none()
                || request.reason.is_none_or(|r| r.trim().is_empty()))
        {
            return Err(E::MissingApplyArguments);
        }
        if intent.operation_id != derived
            || intent.origin_id != source.origin_id
            || intent.base_revision != source.definition_revision
            || intent.registry_digest != source.mutable_registry_digest
        {
            return Err(E::Unauthorized);
        }
        if request.mode == LocalApplyMode::Apply
            && (intent.request_sha256 != request_sha256
                || request.expected_digest != Some(intent.new_revision.as_str()))
        {
            return Err(E::Unauthorized);
        }
        let mut settlement = record.settlement.clone();
        if settlement.is_none()
            && let Some(fence) = &record.fence
            && apply_dispatch::committed(&resources.service, intent, resources.workflow.as_str())
                .map_err(|_| E::Unauthorized)?
                .as_deref()
                == Some(fence.as_str())
        {
            let committed = DefinitionApplySettlement::Committed {
                new_revision: intent.new_revision.clone(),
            };
            store
                .settle_fenced_local_definition_apply(intent, owner, fence, &committed)
                .map_err(|_| E::Unauthorized)?;
            settlement = Some(committed);
        }
        let outcome = match &settlement {
            Some(DefinitionApplySettlement::Committed { new_revision }) => {
                let db_origin = source.origin_id == format!("db:{}", resources.workflow.as_str());
                let expected_db_fence = format!("db-{}", intent.operation_id);
                let fence_ok = if db_origin {
                    record.fence.as_deref() == Some(expected_db_fence.as_str())
                } else {
                    record.fence.is_some()
                        && apply_dispatch::committed(
                            &resources.service,
                            intent,
                            resources.workflow.as_str(),
                        )
                        .map_err(|_| E::Unauthorized)?
                        .as_deref()
                            == record.fence.as_deref()
                };
                if !fence_ok {
                    return Err(E::Unauthorized);
                }
                Some(("applied", None, Some(new_revision.clone())))
            }
            Some(DefinitionApplySettlement::Rejected { reason }) => {
                Some(("rejected", Some(reason.clone()), None))
            }
            None if request.mode == LocalApplyMode::Propose || record.fence.is_some() => Some((
                "pending",
                Some("definition apply is in progress".into()),
                Some(intent.new_revision.clone()),
            )),
            None => None,
        };
        if let Some((status, reason, digest)) = outcome {
            return Ok(LocalApplyOutcome {
                status: status.into(),
                reason,
                change_set_id: derived,
                expected_digest: digest,
                base_revision: source.definition_revision,
                proposal_id: proposer,
                replayed: true,
            });
        }
        // An unfenced intent can safely retry; begin below verifies the full
        // recomputed intent before allowing publication.
    }
    let document = match catalog.open_pinned_definition(&source) {
        Ok(doc) => doc,
        Err(_) if source.origin_id == format!("db:{}", resources.workflow.as_str()) => {
            open_db_pinned_definition(store, resources.workflow.as_str(), &source)
                .ok_or(E::PinUnavailable)?
        }
        Err(_) => return Err(E::PinUnavailable),
    };
    let pending = apply_authority::resolve_pending(&document, &loaded.snapshot)
        .map_err(|_| E::Unauthorized)?;
    let context_sha256 =
        apply_dispatch::value_hash(pending.inputs.context).map_err(|_| E::Unauthorized)?;
    let proposal_sha256 =
        apply_dispatch::value_hash(pending.inputs.proposal).map_err(|_| E::Unauthorized)?;
    let proposal_id = pending.proposer_execution.to_string();
    let change_set_id = format!(
        "cs-{}",
        &apply_dispatch::hash(
            &serde_json::to_vec(&json!([
                request.source_session_id,
                pending.proposer_execution,
                context_sha256,
                proposal_sha256,
                source.definition_revision
            ]))
            .map_err(|_| E::Unauthorized)?
        )[..32]
    );
    if request.change_set_id.is_some_and(|id| id != change_set_id) {
        return Err(E::ChangeSetMismatch);
    }
    if request.proposal_id.is_some_and(|id| id != proposal_id) {
        return Err(E::ProposalMismatch);
    }
    if request.mode == LocalApplyMode::Apply
        && (request.change_set_id.is_none()
            || request.expected_digest.is_none()
            || request.reason.is_none_or(|r| r.trim().is_empty()))
    {
        return Err(E::MissingApplyArguments);
    }
    let request_sha256 = apply_dispatch::value_hash(&json!({"changeSetId":change_set_id, "reason":request.reason, "messages":loaded.snapshot.messages, "executions":loaded.snapshot.executions})).map_err(|_| E::Unauthorized)?;
    let port = resources.port();
    #[cfg(test)]
    let port = apply_dispatch::ApplyPort { fence_hook, ..port };
    let output = improve_apply::execute_with_writer(
        &|id| (port.active)(id),
        improve_apply::ApplyInvocation {
            grant: &grant,
            ceiling: &ceiling,
            owner,
            workflow: &resources.workflow,
            origin: &resources.origin,
            pinned: &document,
            context_step: &pending.inputs.context_step,
            context_node: &pending.inputs.context_node,
            context: pending.inputs.context,
            proposal: pending.inputs.proposal,
            extra_excluded: &resources.excluded,
            validation: &port.validation,
        },
        &|_, query, raw, replacement| {
            let revision = apply_dispatch::hash(replacement);
            if request.mode == LocalApplyMode::Propose {
                return Ok(revision);
            }
            if request.expected_digest != Some(revision.as_str()) {
                return Err(AdapterError("local_digest_mismatch".into()));
            }
            if cancel.is_cancelled() {
                return Err(AdapterError("workflow operation unauthorized".into()));
            }
            let intent = DefinitionApplyIntent {
                owner: owner.into(),
                session_id: request.source_session_id.clone(),
                execution_id: pending.apply_execution.clone(),
                step_id: pending.apply_step.clone(),
                operation_id: change_set_id.clone(),
                origin_id: source.origin_id.clone(),
                base_revision: source.definition_revision.clone(),
                registry_digest: source.mutable_registry_digest.clone(),
                new_revision: revision,
                context_sha256: context_sha256.clone(),
                proposal_sha256: proposal_sha256.clone(),
                request_sha256: request_sha256.clone(),
            };
            publish_local_fenced(
                &port,
                store,
                &intent,
                &source,
                query,
                raw,
                replacement,
                resources.workflow.as_str(),
                cancel,
            )
            .inspect_err(|error| {
                // Only a genuine registry conflict may settle an unfenced intent.
                if error.0 == "definition_conflict" {
                    let _ = store.reject_unfenced_local_definition_apply(
                        &intent,
                        owner,
                        "definition_conflict",
                    );
                }
            })
            .and_then(|revision| {
                if cancel.is_cancelled() {
                    Err(AdapterError("workflow operation unauthorized".into()))
                } else {
                    Ok(revision)
                }
            })
        },
    )
    .or_else(map_publication_error)
    .map_err(|e| {
        if e.0 == "local_digest_mismatch" {
            E::DigestMismatch
        } else {
            E::Unauthorized
        }
    })?;
    let status = output["status"].as_str().ok_or(E::Unauthorized)?;
    Ok(LocalApplyOutcome {
        status: if request.mode == LocalApplyMode::Propose && status == "applied" {
            "proposed"
        } else {
            status
        }
        .into(),
        reason: output["reason"].as_str().map(str::to_owned),
        change_set_id,
        expected_digest: output["revision"].as_str().map(str::to_owned),
        base_revision: source.definition_revision,
        proposal_id,
        replayed: false,
    })
}

fn map_publication_error(error: AdapterError) -> Result<Value, AdapterError> {
    if error.0 == "definition_conflict" {
        Ok(json!({"status":"rejected","reason":"definition_conflict","revision":null}))
    } else {
        Err(error)
    }
}

fn open_db_pinned_definition(
    store: &SqliteStore,
    workflow_id: &str,
    source: &WorkflowSourcePin,
) -> Option<noko_registry::definition::document::Document> {
    use noko_store_sqlite::workflows::{
        CallerVisibility, WorkflowSourceKind, lookup_visible_workflow,
    };
    let record =
        lookup_visible_workflow(store, workflow_id, &CallerVisibility::default()).ok()??;
    if record.source_kind != WorkflowSourceKind::User || !record.active {
        return None;
    }
    let raw_hash = apply_dispatch::hash(record.definition_json.as_bytes());
    if source.definition_revision != raw_hash && source.definition_revision != record.digest {
        return None;
    }
    let workflow: noko_workflow::model::AuthoredWorkflow =
        serde_json::from_str(&record.definition_json).ok()?;
    let payloads_val: Value = serde_json::from_str(&record.payloads_json).ok()?;
    let mut node_payloads = noko_workflow::validate::NodePayloads::new();
    if let Some(obj) = payloads_val.as_object() {
        for (key, value) in obj {
            let node_id = noko_workflow::model::NodeId::new(key).ok()?;
            node_payloads.insert(node_id, value.clone());
        }
    }
    let mut authored_files = std::collections::BTreeMap::new();
    authored_files.insert("workflow.json".into(), record.definition_json);
    Some(noko_registry::definition::document::Document {
        format_version: 1,
        runtime: noko_registry::definition::document::Runtime {
            workflow,
            node_payloads,
            package_manifest: None,
        },
        authored_files,
    })
}

// Local publication uses the same registry fence and receipt protocol as in-session
// apply, but authenticates its terminal source via the local-operator store API.
#[allow(clippy::too_many_arguments)]
fn publish_local_fenced(
    port: &apply_dispatch::ApplyPort<'_>,
    store: &SqliteStore,
    intent: &DefinitionApplyIntent,
    source: &WorkflowSourcePin,
    query: &noko_registry::catalog::WorkflowQuery,
    raw: &[u8],
    replacement: &[u8],
    workflow_id: &str,
    cancel: &CancellationToken,
) -> Result<String, AdapterError> {
    use noko_registry::{catalog::CatalogError, mutable::MutableError};
    let unauthorized = || AdapterError("workflow operation unauthorized".into());
    if source.origin_id == format!("db:{workflow_id}") {
        use noko_store_sqlite::workflows::{
            CallerVisibility, WorkflowSourceKind, admit_workflow, lookup_visible_workflow,
            read_workflow_assets, update_user_workflow,
        };
        let record = store
            .begin_local_definition_apply(intent, &intent.owner)
            .map_err(|_| unauthorized())?;
        if record.settlement.is_some() || record.fence.is_some() {
            return Err(unauthorized());
        }
        let current = lookup_visible_workflow(store, workflow_id, &CallerVisibility::default())
            .map_err(|_| unauthorized())?
            .ok_or_else(unauthorized)?;
        if current.source_kind != WorkflowSourceKind::User || !current.active {
            return Err(unauthorized());
        }
        if current.definition_json.as_bytes() != raw {
            return Err(AdapterError("definition_conflict".into()));
        }
        let assets = read_workflow_assets(store, workflow_id, current.revision)
            .map_err(|_| unauthorized())?;
        let replacement_str = std::str::from_utf8(replacement).map_err(|_| unauthorized())?;
        let admitted = admit_workflow(
            replacement_str,
            &current.payloads_json,
            &assets,
            &port.validation,
        )
        .map_err(|_| unauthorized())?;
        if cancel.is_cancelled() {
            return Err(unauthorized());
        }
        let tx_id = format!("db-{}", intent.operation_id);
        store
            .fence_local_definition_apply(intent, &intent.owner, &tx_id)
            .map_err(|_| unauthorized())?;
        update_user_workflow(store, &admitted, Some(current.revision))
            .map_err(|_| AdapterError("definition_conflict".into()))?;
        if cancel.is_cancelled() {
            return Err(unauthorized());
        }
        store
            .settle_fenced_local_definition_apply(
                intent,
                &intent.owner,
                &tx_id,
                &DefinitionApplySettlement::Committed {
                    new_revision: intent.new_revision.clone(),
                },
            )
            .map_err(|_| unauthorized())?;
        return Ok(intent.new_revision.clone());
    }
    let record = store
        .begin_local_definition_apply(intent, &intent.owner)
        .map_err(|_| unauthorized())?;
    if record.settlement.is_some()
        || record.fence.is_some()
        || apply_dispatch::committed(port.service, intent, workflow_id)?.is_some()
    {
        return Err(unauthorized());
    }
    let op = apply_dispatch::operation(intent);
    let fence_failed = std::sync::atomic::AtomicBool::new(false);
    let receipt = port
        .service
        .update_definition_for_pin_with_receipt_fenced(
            source,
            &op,
            query,
            &|id| (port.active)(id),
            &|current| {
                if current
                    .authored_files
                    .get("workflow.json")
                    .map(String::as_bytes)
                    != Some(raw)
                {
                    return Err(MutableError::RegistryConflict);
                }
                Ok(replacement.to_vec())
            },
            &|transaction_id, operation| {
                #[cfg(test)]
                (port.fence_hook)(false);
                if cancel.is_cancelled() || operation != &op {
                    fence_failed.store(true, std::sync::atomic::Ordering::Relaxed);
                    return Err(MutableError::RegistryConflict);
                }
                store
                    .fence_local_definition_apply(intent, &intent.owner, transaction_id)
                    .map_err(|_| {
                        fence_failed.store(true, std::sync::atomic::Ordering::Relaxed);
                        MutableError::RegistryConflict
                    })?;
                #[cfg(test)]
                (port.fence_hook)(true);
                Ok(())
            },
        )
        .map_err(|error| match error {
            CatalogError::Mutable(MutableError::RegistryConflict)
                if !fence_failed.load(std::sync::atomic::Ordering::Relaxed) =>
            {
                AdapterError("definition_conflict".into())
            }
            _ => unauthorized(),
        })?;
    if receipt.operation != op
        || receipt.workflow_id != workflow_id
        || receipt.transaction_id.is_empty()
        || receipt.after.is_empty()
    {
        return Err(unauthorized());
    }
    if cancel.is_cancelled() {
        return Err(unauthorized());
    }
    store
        .settle_fenced_local_definition_apply(
            intent,
            &intent.owner,
            &receipt.transaction_id,
            &DefinitionApplySettlement::Committed {
                new_revision: intent.new_revision.clone(),
            },
        )
        .map_err(|_| unauthorized())?;
    Ok(intent.new_revision.clone())
}

#[cfg(all(test, unix))]
#[path = "local_apply_tests.rs"]
mod tests;
