//! Pure in-memory workflow registry model mirroring `formal/NokoSpec/Core/WorkflowRegistryDb.lean`
//! for `noko-formal-harness` differential oracle tests (`d39-06`).
#![forbid(unsafe_code)]

use std::collections::BTreeSet;

use serde_json::Value;

use super::admission::{
    is_compact_json as admission_is_compact_json, is_hex64 as admission_is_hex64,
    valid_workflow_id as admission_valid_workflow_id,
};
pub use super::types::PackageScope;

/// Pure model owner matching `NokoSpec.Core.WorkflowRegistryDb.WorkflowOwner`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ModelWorkflowOwner {
    User,
    Package {
        scope: PackageScope,
        store_root: String,
        package: String,
    },
}

/// Pure model row matching `NokoSpec.Core.WorkflowRegistryDb.WorkflowRow`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ModelWorkflowRow {
    pub id: String,
    pub definition_json: String,
    pub payloads_json: String,
    pub digest: String,
    pub owner: ModelWorkflowOwner,
    pub active: bool,
    pub revision: u64,
}

/// Pure model error matching `NokoSpec.Core.WorkflowRegistryDb.RegistryError`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ModelRegistryError {
    NotFound,
    OwnershipConflict,
    InvalidInput,
}

/// Exact workflow ID predicate (`WorkflowRegistryDb.validWorkflowId`).
#[must_use]
pub fn valid_workflow_id(s: &str) -> bool {
    admission_valid_workflow_id(s)
}

/// Lowercase 64-hex predicate (`WorkflowRegistryDb.isHex64`).
#[must_use]
pub fn is_hex64(s: &str) -> bool {
    admission_is_hex64(s)
}

/// Compact canonical JSON predicate (`WorkflowRegistryDb.isCompactJson`).
#[must_use]
pub fn is_compact_json(s: &str) -> bool {
    admission_is_compact_json(s)
}

fn is_valid_abs_path(path: &str) -> bool {
    if path.is_empty() || !path.starts_with('/') || path.as_bytes().contains(&0) {
        return false;
    }
    !path.split('/').any(|seg| seg == "..")
}

/// Owner validity predicate (`WorkflowRegistryDb.ownerValid`).
#[must_use]
pub fn owner_valid(owner: &ModelWorkflowOwner) -> bool {
    match owner {
        ModelWorkflowOwner::User => true,
        ModelWorkflowOwner::Package {
            store_root,
            package,
            ..
        } => is_valid_abs_path(store_root) && !package.is_empty(),
    }
}

fn concrete_node_kind(kind: &str) -> bool {
    matches!(
        kind,
        "agent" | "command" | "container" | "sleep" | "plugin" | "addon" | "projection"
    )
}

fn valid_simple_payload_field(key: &str, value: &Value) -> bool {
    match key {
        "id"
        | "description"
        | "prompt"
        | "systemPrompt"
        | "promptTemplate"
        | "systemPromptTemplate"
        | "model"
        | "workingDirectory"
        | "baseURL"
        | "apiKeyEnvironment"
        | "systemPromptTemplateFile"
        | "promptTemplateFile"
        | "sessionStartPromptTemplate"
        | "sessionStartPromptTemplateFile" => value.is_string(),
        "requiredEnvironment" => value
            .as_array()
            .is_some_and(|arr| arr.iter().all(Value::is_string)),
        "includeRuntimeVariablesInPrompt" | "modelFreeze" => value.is_boolean(),
        "nodeType" => match value {
            Value::Null => true,
            Value::String(name) => matches!(
                name.as_str(),
                "agent" | "command" | "container" | "sleep" | "user-action" | "plugin" | "addon"
            ),
            _ => false,
        },
        _ => false,
    }
}

/// Pure workflow admission (`WorkflowRegistryDb.admitWorkflow`).
///
/// Parses both JSON objects, enforces joint definition + payload semantics,
/// serializes both compactly via `serde_json::to_string`, and validates the 64-hex digest.
pub fn admit_workflow_pure<F>(
    raw_def: &str,
    raw_payloads: &str,
    digest_fn: F,
) -> Result<(String, String, String, String), ModelRegistryError>
where
    F: FnOnce(&str) -> String,
{
    let def_val: Value =
        serde_json::from_str(raw_def).map_err(|_| ModelRegistryError::InvalidInput)?;
    let Some(def_obj) = def_val.as_object() else {
        return Err(ModelRegistryError::InvalidInput);
    };
    let id = def_obj
        .get("id")
        .and_then(Value::as_str)
        .or_else(|| def_obj.get("workflowId").and_then(Value::as_str))
        .ok_or(ModelRegistryError::InvalidInput)?;
    if !valid_workflow_id(id) {
        return Err(ModelRegistryError::InvalidInput);
    }

    let nodes_arr = def_obj
        .get("nodes")
        .and_then(Value::as_array)
        .ok_or(ModelRegistryError::InvalidInput)?;
    let mut node_ids = BTreeSet::new();
    for node in nodes_arr {
        let obj = node.as_object().ok_or(ModelRegistryError::InvalidInput)?;
        let node_id = obj
            .get("id")
            .and_then(Value::as_str)
            .ok_or(ModelRegistryError::InvalidInput)?;
        let kind = obj
            .get("kind")
            .and_then(Value::as_str)
            .ok_or(ModelRegistryError::InvalidInput)?;
        if !concrete_node_kind(kind) || !node_ids.insert(node_id) {
            return Err(ModelRegistryError::InvalidInput);
        }
    }

    let steps_arr = def_obj
        .get("steps")
        .and_then(Value::as_array)
        .ok_or(ModelRegistryError::InvalidInput)?;
    if steps_arr.is_empty() {
        return Err(ModelRegistryError::InvalidInput);
    }
    let mut step_ids = BTreeSet::new();
    for step in steps_arr {
        let obj = step.as_object().ok_or(ModelRegistryError::InvalidInput)?;
        let step_id = obj
            .get("id")
            .and_then(Value::as_str)
            .ok_or(ModelRegistryError::InvalidInput)?;
        let step_node_id = obj
            .get("nodeId")
            .and_then(Value::as_str)
            .ok_or(ModelRegistryError::InvalidInput)?;
        if !step_ids.insert(step_id) || !node_ids.contains(step_node_id) {
            return Err(ModelRegistryError::InvalidInput);
        }
    }

    let payloads_val: Value =
        serde_json::from_str(raw_payloads).map_err(|_| ModelRegistryError::InvalidInput)?;
    let Some(payloads_obj) = payloads_val.as_object() else {
        return Err(ModelRegistryError::InvalidInput);
    };
    for (node_id, payload) in payloads_obj {
        if !node_ids.contains(node_id.as_str()) {
            return Err(ModelRegistryError::InvalidInput);
        }
        let Some(fields) = payload.as_object() else {
            return Err(ModelRegistryError::InvalidInput);
        };
        for (key, value) in fields {
            if key == "id" {
                if value.as_str() != Some(node_id.as_str()) {
                    return Err(ModelRegistryError::InvalidInput);
                }
            } else if !valid_simple_payload_field(key, value) {
                return Err(ModelRegistryError::InvalidInput);
            }
        }
    }

    let compact_def =
        serde_json::to_string(&def_val).map_err(|_| ModelRegistryError::InvalidInput)?;
    let compact_payloads =
        serde_json::to_string(&payloads_val).map_err(|_| ModelRegistryError::InvalidInput)?;
    let digest = digest_fn(&compact_def);
    if !is_hex64(&digest) {
        return Err(ModelRegistryError::InvalidInput);
    }
    Ok((id.to_owned(), compact_def, compact_payloads, digest))
}

/// Visibility predicate (`WorkflowRegistryDb.isVisibleTo`).
#[must_use]
pub fn is_visible_to(
    caller_project_store: Option<&str>,
    requested_scope: Option<PackageScope>,
    row: &ModelWorkflowRow,
) -> bool {
    match &row.owner {
        ModelWorkflowOwner::User => requested_scope.is_none(),
        ModelWorkflowOwner::Package {
            scope: PackageScope::User,
            ..
        } => requested_scope.is_none() || requested_scope == Some(PackageScope::User),
        ModelWorkflowOwner::Package {
            scope: PackageScope::Project,
            store_root,
            ..
        } => {
            (requested_scope.is_none() || requested_scope == Some(PackageScope::Project))
                && caller_project_store == Some(store_root.as_str())
        }
    }
}

/// Active visible lookup (`WorkflowRegistryDb.lookupActiveWorkflow`).
#[must_use]
pub fn lookup_active_workflow<'a>(
    db: &'a [ModelWorkflowRow],
    id: &str,
    caller_project_store: Option<&str>,
    requested_scope: Option<PackageScope>,
) -> Option<&'a ModelWorkflowRow> {
    db.iter().find(|row| {
        row.id == id && row.active && is_visible_to(caller_project_store, requested_scope, row)
    })
}

/// Register a user-owned workflow in the pure model (`WorkflowRegistryDb.registerUserWorkflow`).
pub fn register_user_workflow<F>(
    db: &[ModelWorkflowRow],
    raw_def: &str,
    raw_payloads: &str,
    overwrite: bool,
    digest_fn: F,
) -> Result<Vec<ModelWorkflowRow>, ModelRegistryError>
where
    F: FnOnce(&str) -> String,
{
    let (id, definition_json, payloads_json, digest) =
        admit_workflow_pure(raw_def, raw_payloads, digest_fn)?;
    if let Some(existing) = db.iter().find(|r| r.id == id) {
        if existing.owner != ModelWorkflowOwner::User || !overwrite {
            return Err(ModelRegistryError::OwnershipConflict);
        }
        let mut next = db.to_vec();
        for row in &mut next {
            if row.id == id {
                row.definition_json = definition_json.clone();
                row.payloads_json = payloads_json.clone();
                row.digest = digest.clone();
                row.revision += 1;
            }
        }
        return Ok(next);
    }
    let mut next = db.to_vec();
    next.push(ModelWorkflowRow {
        id,
        definition_json,
        payloads_json,
        digest,
        owner: ModelWorkflowOwner::User,
        active: true,
        revision: 1,
    });
    Ok(next)
}

/// Update an existing user-owned workflow in the pure model (`WorkflowRegistryDb.updateUserWorkflow`).
pub fn update_user_workflow<F>(
    db: &[ModelWorkflowRow],
    raw_def: &str,
    raw_payloads: &str,
    digest_fn: F,
) -> Result<Vec<ModelWorkflowRow>, ModelRegistryError>
where
    F: FnOnce(&str) -> String,
{
    let (id, definition_json, payloads_json, digest) =
        admit_workflow_pure(raw_def, raw_payloads, digest_fn)?;
    let Some(existing) = db.iter().find(|r| r.id == id) else {
        return Err(ModelRegistryError::NotFound);
    };
    if existing.owner != ModelWorkflowOwner::User {
        return Err(ModelRegistryError::OwnershipConflict);
    }
    let mut next = db.to_vec();
    for row in &mut next {
        if row.id == id {
            row.definition_json = definition_json.clone();
            row.payloads_json = payloads_json.clone();
            row.digest = digest.clone();
            row.revision += 1;
        }
    }
    Ok(next)
}

/// Delete a user-owned workflow in the pure model (`WorkflowRegistryDb.deleteUserWorkflow`).
pub fn delete_user_workflow(
    db: &[ModelWorkflowRow],
    id: &str,
) -> Result<Vec<ModelWorkflowRow>, ModelRegistryError> {
    if db
        .iter()
        .any(|row| row.id == id && row.owner != ModelWorkflowOwner::User)
    {
        return Err(ModelRegistryError::OwnershipConflict);
    }
    if !db.iter().any(|row| row.id == id) {
        return Err(ModelRegistryError::NotFound);
    }
    Ok(db.iter().filter(|row| row.id != id).cloned().collect())
}

/// All-or-nothing package install in the pure model (`WorkflowRegistryDb.syncPackageInstall`).
pub fn sync_package_install<F>(
    db: &[ModelWorkflowRow],
    scope: PackageScope,
    store_root: &str,
    package: &str,
    batch: &[(&str, &str)],
    overwrite: bool,
    digest_fn: F,
) -> Result<Vec<ModelWorkflowRow>, ModelRegistryError>
where
    F: Fn(&str) -> String,
{
    let owner = ModelWorkflowOwner::Package {
        scope,
        store_root: store_root.to_owned(),
        package: package.to_owned(),
    };
    if !owner_valid(&owner) {
        return Err(ModelRegistryError::InvalidInput);
    }
    let mut admitted = Vec::with_capacity(batch.len());
    let mut seen = BTreeSet::new();
    for (raw_def, raw_payloads) in batch {
        let entry = admit_workflow_pure(raw_def, raw_payloads, &digest_fn)?;
        if !seen.insert(entry.0.clone()) {
            return Err(ModelRegistryError::OwnershipConflict);
        }
        if let Some(existing) = db.iter().find(|r| r.id == entry.0)
            && (existing.owner != owner || !overwrite)
        {
            return Err(ModelRegistryError::OwnershipConflict);
        }
        admitted.push(entry);
    }
    let mut next = db.to_vec();
    for (id, definition_json, payloads_json, digest) in admitted {
        if let Some(existing) = next.iter_mut().find(|r| r.id == id) {
            existing.definition_json = definition_json;
            existing.payloads_json = payloads_json;
            existing.digest = digest;
            existing.revision += 1;
        } else {
            next.push(ModelWorkflowRow {
                id,
                definition_json,
                payloads_json,
                digest,
                owner: owner.clone(),
                active: true,
                revision: 1,
            });
        }
    }
    Ok(next)
}

/// Scoped package update in the pure model (`WorkflowRegistryDb.syncPackageUpdate`).
pub fn sync_package_update<F>(
    db: &[ModelWorkflowRow],
    scope: PackageScope,
    store_root: &str,
    package: &str,
    batch: &[(&str, &str)],
    digest_fn: F,
) -> Result<Vec<ModelWorkflowRow>, ModelRegistryError>
where
    F: Fn(&str) -> String,
{
    let owner = ModelWorkflowOwner::Package {
        scope,
        store_root: store_root.to_owned(),
        package: package.to_owned(),
    };
    if !owner_valid(&owner) {
        return Err(ModelRegistryError::InvalidInput);
    }
    let mut admitted = Vec::with_capacity(batch.len());
    let mut seen = BTreeSet::new();
    for (raw_def, raw_payloads) in batch {
        let entry = admit_workflow_pure(raw_def, raw_payloads, &digest_fn)?;
        if !seen.insert(entry.0.clone()) {
            return Err(ModelRegistryError::OwnershipConflict);
        }
        if let Some(existing) = db.iter().find(|r| r.id == entry.0)
            && existing.owner != owner
        {
            return Err(ModelRegistryError::OwnershipConflict);
        }
        admitted.push(entry);
    }
    let mut next: Vec<ModelWorkflowRow> = db
        .iter()
        .filter(|r| r.owner != owner || seen.contains(&r.id))
        .cloned()
        .collect();
    for (id, definition_json, payloads_json, digest) in admitted {
        if let Some(existing) = next.iter_mut().find(|r| r.id == id) {
            existing.definition_json = definition_json;
            existing.payloads_json = payloads_json;
            existing.digest = digest;
            existing.revision += 1;
        } else {
            next.push(ModelWorkflowRow {
                id,
                definition_json,
                payloads_json,
                digest,
                owner: owner.clone(),
                active: true,
                revision: 1,
            });
        }
    }
    Ok(next)
}

/// Scoped package remove in the pure model (`WorkflowRegistryDb.syncPackageRemove`).
#[must_use]
pub fn sync_package_remove(
    db: &[ModelWorkflowRow],
    scope: PackageScope,
    store_root: &str,
    package: &str,
) -> Vec<ModelWorkflowRow> {
    let target = ModelWorkflowOwner::Package {
        scope,
        store_root: store_root.to_owned(),
        package: package.to_owned(),
    };
    db.iter()
        .filter(|row| row.owner != target)
        .cloned()
        .collect()
}
