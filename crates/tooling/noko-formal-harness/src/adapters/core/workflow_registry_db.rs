use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_store_sqlite::workflows::model::{
    ModelRegistryError, ModelWorkflowOwner, ModelWorkflowRow, PackageScope, admit_workflow_pure,
    delete_user_workflow, is_compact_json, is_hex64, is_visible_to, lookup_active_workflow,
    owner_valid, register_user_workflow, sync_package_install, sync_package_remove,
    sync_package_update, update_user_workflow, valid_workflow_id,
};
use serde_json::{Value, json};

macro_rules! direct {
    ($name:literal, $call:ident) => {
        AdapterEntry {
            module: "Core.WorkflowRegistryDb",
            function: $name,
            kind: AdapterKind::Direct { call: $call },
        }
    };
}

pub const ENTRIES: &[AdapterEntry] = &[
    direct!("validWorkflowId", valid_workflow_id_adapter),
    direct!("isHex64", is_hex64_adapter),
    direct!("isCompactJson", is_compact_json_adapter),
    direct!("admitWorkflow", admit_workflow_adapter),
    direct!("ownerValid", owner_valid_adapter),
    direct!("isVisibleTo", is_visible_to_adapter),
    direct!("lookupActiveWorkflow", lookup_active_workflow_adapter),
    direct!("registerUserWorkflow", register_user_workflow_adapter),
    direct!("updateUserWorkflow", update_user_workflow_adapter),
    direct!("deleteUserWorkflow", delete_user_workflow_adapter),
    direct!("syncPackageInstall", sync_package_install_adapter),
    direct!("syncPackageUpdate", sync_package_update_adapter),
    direct!("syncPackageRemove", sync_package_remove_adapter),
];

fn err(key: &str) -> AdapterError {
    AdapterError::Decode(key.into())
}

fn string<'a>(v: &'a Value, k: &str) -> Result<&'a str, AdapterError> {
    v.get(k).and_then(Value::as_str).ok_or_else(|| err(k))
}

fn boolean(v: &Value, k: &str) -> Result<bool, AdapterError> {
    v.get(k).and_then(Value::as_bool).ok_or_else(|| err(k))
}

fn opt_string<'a>(v: &'a Value, k: &str) -> Result<Option<&'a str>, AdapterError> {
    match v.get(k) {
        Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(s.as_str())),
        _ => Err(err(k)),
    }
}

fn decode_scope(v: &Value) -> Result<PackageScope, AdapterError> {
    match v.as_str() {
        Some("user") => Ok(PackageScope::User),
        Some("project") => Ok(PackageScope::Project),
        _ => Err(err("scope")),
    }
}

fn decode_opt_scope(v: &Value, k: &str) -> Result<Option<PackageScope>, AdapterError> {
    match v.get(k) {
        Some(Value::Null) => Ok(None),
        Some(other) => Ok(Some(decode_scope(other)?)),
        None => Err(err(k)),
    }
}

fn decode_owner(v: &Value) -> Result<ModelWorkflowOwner, AdapterError> {
    match string(v, "kind")? {
        "user" => Ok(ModelWorkflowOwner::User),
        "package" => Ok(ModelWorkflowOwner::Package {
            scope: decode_scope(v.get("scope").ok_or_else(|| err("scope"))?)?,
            store_root: string(v, "storeRoot")?.to_owned(),
            package: string(v, "package")?.to_owned(),
        }),
        _ => Err(err("owner.kind")),
    }
}

fn encode_scope(scope: PackageScope) -> &'static str {
    match scope {
        PackageScope::User => "user",
        PackageScope::Project => "project",
    }
}

fn encode_owner(owner: &ModelWorkflowOwner) -> Value {
    match owner {
        ModelWorkflowOwner::User => json!({"kind": "user"}),
        ModelWorkflowOwner::Package {
            scope,
            store_root,
            package,
        } => json!({
            "kind": "package",
            "scope": encode_scope(*scope),
            "storeRoot": store_root,
            "package": package,
        }),
    }
}

fn decode_row(v: &Value) -> Result<ModelWorkflowRow, AdapterError> {
    let revision = string(v, "revision")?
        .parse::<u64>()
        .map_err(|_| err("revision"))?;
    Ok(ModelWorkflowRow {
        id: string(v, "id")?.to_owned(),
        definition_json: string(v, "definitionJson")?.to_owned(),
        payloads_json: string(v, "payloadsJson")?.to_owned(),
        digest: string(v, "digest")?.to_owned(),
        owner: decode_owner(v.get("owner").ok_or_else(|| err("owner"))?)?,
        active: boolean(v, "active")?,
        revision,
    })
}

fn encode_row(row: &ModelWorkflowRow) -> Value {
    json!({
        "id": row.id,
        "definitionJson": row.definition_json,
        "payloadsJson": row.payloads_json,
        "digest": row.digest,
        "owner": encode_owner(&row.owner),
        "active": row.active,
        "revision": row.revision.to_string(),
    })
}

fn decode_rows(v: &Value) -> Result<Vec<ModelWorkflowRow>, AdapterError> {
    let arr = v.as_array().ok_or_else(|| err("db"))?;
    arr.iter().map(decode_row).collect()
}

fn decode_batch(v: &Value) -> Result<Vec<(String, String)>, AdapterError> {
    let arr = v.as_array().ok_or_else(|| err("batch"))?;
    arr.iter()
        .map(|item| {
            Ok((
                string(item, "rawDef")?.to_owned(),
                string(item, "rawPayloads")?.to_owned(),
            ))
        })
        .collect()
}

fn encode_error(e: ModelRegistryError) -> &'static str {
    match e {
        ModelRegistryError::NotFound => "notFound",
        ModelRegistryError::OwnershipConflict => "ownershipConflict",
        ModelRegistryError::InvalidInput => "invalidInput",
    }
}

fn encode_db_result(res: Result<Vec<ModelWorkflowRow>, ModelRegistryError>) -> Value {
    match res {
        Ok(rows) => json!({"ok": rows.iter().map(encode_row).collect::<Vec<_>>()}),
        Err(e) => json!({"error": encode_error(e)}),
    }
}

fn valid_workflow_id_adapter(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(valid_workflow_id(string(v, "id")?)))
}

fn is_hex64_adapter(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(is_hex64(string(v, "digest")?)))
}

fn is_compact_json_adapter(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(is_compact_json(string(v, "raw")?)))
}

fn admit_workflow_adapter(v: &Value) -> Result<Value, AdapterError> {
    let raw_def = string(v, "rawDef")?;
    let raw_payloads = string(v, "rawPayloads")?;
    let digest = string(v, "digest")?.to_owned();
    Ok(
        match admit_workflow_pure(raw_def, raw_payloads, |_| digest) {
            Ok((id, definition_json, payloads_json, digest)) => json!({"ok": {
                "id": id,
                "definitionJson": definition_json,
                "payloadsJson": payloads_json,
                "digest": digest,
            }}),
            Err(e) => json!({"error": encode_error(e)}),
        },
    )
}

fn owner_valid_adapter(v: &Value) -> Result<Value, AdapterError> {
    let owner = decode_owner(v.get("owner").ok_or_else(|| err("owner"))?)?;
    Ok(json!(owner_valid(&owner)))
}

fn is_visible_to_adapter(v: &Value) -> Result<Value, AdapterError> {
    let caller = opt_string(v, "callerProjectStore")?;
    let scope = decode_opt_scope(v, "requestedScope")?;
    let row = decode_row(v.get("row").ok_or_else(|| err("row"))?)?;
    Ok(json!(is_visible_to(caller, scope, &row)))
}

fn lookup_active_workflow_adapter(v: &Value) -> Result<Value, AdapterError> {
    let db = decode_rows(v.get("db").ok_or_else(|| err("db"))?)?;
    let id = string(v, "id")?;
    let caller = opt_string(v, "callerProjectStore")?;
    let scope = decode_opt_scope(v, "requestedScope")?;
    Ok(match lookup_active_workflow(&db, id, caller, scope) {
        Some(row) => encode_row(row),
        None => Value::Null,
    })
}

fn register_user_workflow_adapter(v: &Value) -> Result<Value, AdapterError> {
    let db = decode_rows(v.get("db").ok_or_else(|| err("db"))?)?;
    let raw_def = string(v, "rawDef")?;
    let raw_payloads = string(v, "rawPayloads")?;
    let overwrite = boolean(v, "overwrite")?;
    let digest = string(v, "digest")?.to_owned();
    Ok(encode_db_result(register_user_workflow(
        &db,
        raw_def,
        raw_payloads,
        overwrite,
        |_| digest,
    )))
}

fn update_user_workflow_adapter(v: &Value) -> Result<Value, AdapterError> {
    let db = decode_rows(v.get("db").ok_or_else(|| err("db"))?)?;
    let raw_def = string(v, "rawDef")?;
    let raw_payloads = string(v, "rawPayloads")?;
    let digest = string(v, "digest")?.to_owned();
    Ok(encode_db_result(update_user_workflow(
        &db,
        raw_def,
        raw_payloads,
        |_| digest,
    )))
}

fn delete_user_workflow_adapter(v: &Value) -> Result<Value, AdapterError> {
    let db = decode_rows(v.get("db").ok_or_else(|| err("db"))?)?;
    let id = string(v, "id")?;
    Ok(encode_db_result(delete_user_workflow(&db, id)))
}

fn sync_package_install_adapter(v: &Value) -> Result<Value, AdapterError> {
    let db = decode_rows(v.get("db").ok_or_else(|| err("db"))?)?;
    let scope = decode_scope(v.get("scope").ok_or_else(|| err("scope"))?)?;
    let store_root = string(v, "storeRoot")?;
    let package = string(v, "package")?;
    let batch_owned = decode_batch(v.get("batch").ok_or_else(|| err("batch"))?)?;
    let batch_refs: Vec<(&str, &str)> = batch_owned
        .iter()
        .map(|(d, p)| (d.as_str(), p.as_str()))
        .collect();
    let overwrite = boolean(v, "overwrite")?;
    let digest = string(v, "digest")?.to_owned();
    Ok(encode_db_result(sync_package_install(
        &db,
        scope,
        store_root,
        package,
        &batch_refs,
        overwrite,
        |_| digest.clone(),
    )))
}

fn sync_package_update_adapter(v: &Value) -> Result<Value, AdapterError> {
    let db = decode_rows(v.get("db").ok_or_else(|| err("db"))?)?;
    let scope = decode_scope(v.get("scope").ok_or_else(|| err("scope"))?)?;
    let store_root = string(v, "storeRoot")?;
    let package = string(v, "package")?;
    let batch_owned = decode_batch(v.get("batch").ok_or_else(|| err("batch"))?)?;
    let batch_refs: Vec<(&str, &str)> = batch_owned
        .iter()
        .map(|(d, p)| (d.as_str(), p.as_str()))
        .collect();
    let digest = string(v, "digest")?.to_owned();
    Ok(encode_db_result(sync_package_update(
        &db,
        scope,
        store_root,
        package,
        &batch_refs,
        |_| digest.clone(),
    )))
}

fn sync_package_remove_adapter(v: &Value) -> Result<Value, AdapterError> {
    let db = decode_rows(v.get("db").ok_or_else(|| err("db"))?)?;
    let scope = decode_scope(v.get("scope").ok_or_else(|| err("scope"))?)?;
    let store_root = string(v, "storeRoot")?;
    let package = string(v, "package")?;
    let rows = sync_package_remove(&db, scope, store_root, package);
    Ok(json!(rows.iter().map(encode_row).collect::<Vec<_>>()))
}
