//! Pure input predicates and unified workflow admission pipeline.
#![forbid(unsafe_code)]

use std::collections::BTreeSet;

use noko_session::store::StoreError;
use noko_workflow::{
    model::{NodeId, WorkflowDefinition, WorkflowId},
    plugin::ValidationContext,
    validate::{DefaultValidator, NodePayloads, ValidationIssue, validate_authored_bytes},
};
use ring::{
    digest::{Context, SHA256},
    rand::{SecureRandom, SystemRandom},
};
use serde_json::Value;

use super::types::{
    AdmittedWorkflow, AssetKind, PackageOwner, WorkflowAsset, WorkflowCatalogError,
};

/// Whether the identifier satisfies the workflow identifier contract
/// (exact match to `WorkflowId::new` plus ASCII/NUL-free).
#[must_use]
pub fn valid_workflow_id(id: &str) -> bool {
    id.is_ascii() && !id.as_bytes().contains(&0) && WorkflowId::new(id).is_ok()
}

/// Whether the input is a lowercase SHA-256 hexadecimal digest.
#[must_use]
pub fn is_hex64(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// Whether the input is already in `serde_json`'s compact canonical representation.
#[must_use]
pub fn is_compact_json(value: &str) -> bool {
    serde_json::from_str::<Value>(value)
        .ok()
        .and_then(|parsed| serde_json::to_string(&parsed).ok())
        .is_some_and(|compact| compact == value)
}

/// Whether an asset relative path satisfies the D39 §4.2 component-wise rules.
///
/// Allows legitimate component names containing `..` (e.g. `app..data/input.txt`),
/// while rejecting empty paths, leading/trailing `/`, `//`, `\`, NUL, `.`, `..`,
/// `/./`, and `/../`.
#[must_use]
pub fn valid_asset_relative_path(path: &str) -> bool {
    if path.is_empty()
        || path.starts_with('/')
        || path.ends_with('/')
        || path.contains("//")
        || path.contains('\\')
        || path.as_bytes().contains(&0)
        || path == "."
        || path == ".."
    {
        return false;
    }
    let wrapped = format!("/{path}/");
    !wrapped.contains("/./") && !wrapped.contains("/../")
}

/// Validate a package owner's `store_root` and `package_name`.
pub fn validate_package_owner(owner: &PackageOwner) -> Result<(), WorkflowCatalogError> {
    validate_store_root(&owner.store_root)?;
    if owner.package_name.is_empty() || owner.package_name.as_bytes().contains(&0) {
        return Err(WorkflowCatalogError::InvalidOwner(
            "package_name must be non-empty and NUL-free".into(),
        ));
    }
    Ok(())
}

/// Validate a canonical package `store_root` string.
pub fn validate_store_root(store_root: &str) -> Result<(), WorkflowCatalogError> {
    if store_root.is_empty() || !store_root.starts_with('/') || store_root.as_bytes().contains(&0) {
        return Err(WorkflowCatalogError::InvalidOwner(
            "store_root must be an absolute NUL-free path".into(),
        ));
    }
    let wrapped = format!("{store_root}/");
    if wrapped.contains("/../") {
        return Err(WorkflowCatalogError::InvalidOwner(
            "store_root must not contain traversal components".into(),
        ));
    }
    Ok(())
}

/// Compute lowercase 64-hex SHA-256 digest of arbitrary bytes using `ring::digest`.
#[must_use]
pub fn sha256_hex(bytes: &[u8]) -> String {
    let digest = ring::digest::digest(&SHA256, bytes);
    encode_hex(digest.as_ref())
}

fn encode_hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        use std::fmt::Write as _;
        let _ = write!(&mut out, "{byte:02x}");
    }
    out
}

/// Generate a lowercase RFC 4122 UUID v4 using `ring::rand::SystemRandom`.
pub fn generate_uuid_v4() -> Result<String, StoreError> {
    let mut uuid = [0_u8; 16];
    SystemRandom::new()
        .fill(&mut uuid)
        .map_err(|_| StoreError::Backend("cannot generate random uuid".into()))?;
    uuid[6] = (uuid[6] & 0x0f) | 0x40;
    uuid[8] = (uuid[8] & 0x3f) | 0x80;
    let hex = encode_hex(&uuid);
    Ok(format!(
        "{}-{}-{}-{}-{}",
        &hex[..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..]
    ))
}

/// Compute the canonical workflow digest over `(definition_json, payloads_json, sorted_assets)`.
#[must_use]
pub fn compute_workflow_digest(
    definition_json: &str,
    payloads_json: &str,
    sorted_assets: &[WorkflowAsset],
) -> String {
    let mut ctx = Context::new(&SHA256);
    ctx.update(definition_json.as_bytes());
    ctx.update(b"\0");
    ctx.update(payloads_json.as_bytes());
    ctx.update(b"\0");
    for asset in sorted_assets {
        ctx.update(asset.relative_path.as_bytes());
        ctx.update(b"\0");
        ctx.update(asset.kind.as_str().as_bytes());
        ctx.update(b"\0");
        ctx.update(if asset.is_executable { b"1" } else { b"0" });
        ctx.update(b"\0");
        if let Some(sha) = &asset.sha256 {
            ctx.update(sha.as_bytes());
        }
        ctx.update(b"\n");
    }
    encode_hex(ctx.finish().as_ref())
}

/// Validate and normalize a slice of `WorkflowAsset`s, returning them sorted by `relative_path`.
pub fn validate_and_sort_assets(
    assets: &[WorkflowAsset],
) -> Result<Vec<WorkflowAsset>, WorkflowCatalogError> {
    let mut seen = BTreeSet::new();
    let mut out = Vec::with_capacity(assets.len());
    for asset in assets {
        if !valid_asset_relative_path(&asset.relative_path) {
            return Err(WorkflowCatalogError::InvalidAssetPath(
                asset.relative_path.clone(),
            ));
        }
        if !seen.insert(asset.relative_path.clone()) {
            return Err(WorkflowCatalogError::InvalidAsset(format!(
                "duplicate asset relative_path '{}'",
                asset.relative_path
            )));
        }
        match asset.kind {
            AssetKind::File => {
                let content = asset.content.as_ref().ok_or_else(|| {
                    WorkflowCatalogError::InvalidAsset(format!(
                        "file asset '{}' is missing content",
                        asset.relative_path
                    ))
                })?;
                let sha = asset.sha256.as_deref().ok_or_else(|| {
                    WorkflowCatalogError::InvalidAsset(format!(
                        "file asset '{}' is missing sha256",
                        asset.relative_path
                    ))
                })?;
                if !is_hex64(sha) {
                    return Err(WorkflowCatalogError::InvalidAsset(format!(
                        "file asset '{}' has non-64-hex sha256",
                        asset.relative_path
                    )));
                }
                let actual = sha256_hex(content);
                if actual != sha {
                    return Err(WorkflowCatalogError::InvalidAsset(format!(
                        "file asset '{}' sha256 mismatch: expected {sha}, actual {actual}",
                        asset.relative_path
                    )));
                }
                out.push(asset.clone());
            }
            AssetKind::Dir => {
                if asset.is_executable || asset.sha256.is_some() || asset.content.is_some() {
                    return Err(WorkflowCatalogError::InvalidAsset(format!(
                        "directory asset '{}' must have is_executable=false, sha256=None, content=None",
                        asset.relative_path
                    )));
                }
                out.push(asset.clone());
            }
        }
    }
    out.sort_by(|a, b| a.relative_path.cmp(&b.relative_path));
    Ok(out)
}

/// Unified workflow admission pipeline (D39 §4.4).
///
/// Parses both JSON objects, enforces `DefaultValidator::validate_with_payloads` on
/// the exact compact-serialized `(definition_json, payloads_json)`, verifies file/dir
/// assets, and computes the lowercase 64-hex SHA-256 digest.
pub fn admit_workflow(
    raw_def: &str,
    raw_payloads: &str,
    assets: &[WorkflowAsset],
    ctx: &ValidationContext<'_>,
) -> Result<AdmittedWorkflow, WorkflowCatalogError> {
    let def_val: Value = serde_json::from_str(raw_def)
        .map_err(|e| WorkflowCatalogError::InvalidJson(format!("definition_json: {e}")))?;
    if !def_val.is_object() {
        return Err(WorkflowCatalogError::InvalidJson(
            "definition_json must be a JSON object".into(),
        ));
    }
    let payloads_val: Value = serde_json::from_str(raw_payloads)
        .map_err(|e| WorkflowCatalogError::InvalidJson(format!("payloads_json: {e}")))?;
    let Some(payloads_obj) = payloads_val.as_object() else {
        return Err(WorkflowCatalogError::InvalidJson(
            "payloads_json must be a JSON object".into(),
        ));
    };

    let definition_json = serde_json::to_string(&def_val)
        .map_err(|e| WorkflowCatalogError::InvalidJson(format!("compact definition_json: {e}")))?;
    let payloads_json = serde_json::to_string(&payloads_val)
        .map_err(|e| WorkflowCatalogError::InvalidJson(format!("compact payloads_json: {e}")))?;
    if !is_compact_json(&definition_json) {
        return Err(WorkflowCatalogError::NotCompactJson(
            "definition_json failed compact verification".into(),
        ));
    }
    if !is_compact_json(&payloads_json) {
        return Err(WorkflowCatalogError::NotCompactJson(
            "payloads_json failed compact verification".into(),
        ));
    }

    let authored = validate_authored_bytes(definition_json.as_bytes())
        .map_err(WorkflowCatalogError::ValidationFailed)?;
    let definition = WorkflowDefinition::materialize(authored).map_err(|e| {
        WorkflowCatalogError::ValidationFailed(vec![ValidationIssue {
            path: String::new(),
            code: "materialize".into(),
            message: e.to_string(),
        }])
    })?;

    let mut node_payloads = NodePayloads::new();
    for (node_key, payload_value) in payloads_obj {
        let node_id = NodeId::new(node_key).map_err(|e| {
            WorkflowCatalogError::ValidationFailed(vec![ValidationIssue {
                path: format!("/payloads/{node_key}"),
                code: "invalidNodeId".into(),
                message: e.to_string(),
            }])
        })?;
        node_payloads.insert(node_id, payload_value.clone());
    }

    let validated = DefaultValidator
        .validate_with_payloads(definition, &node_payloads, ctx)
        .map_err(WorkflowCatalogError::ValidationFailed)?;
    let id = validated.definition.authored().id.as_str().to_owned();
    if !valid_workflow_id(&id) {
        return Err(WorkflowCatalogError::InvalidWorkflowId(id));
    }

    let sorted_assets = validate_and_sort_assets(assets)?;
    let digest = compute_workflow_digest(&definition_json, &payloads_json, &sorted_assets);
    if !is_hex64(&digest) {
        return Err(WorkflowCatalogError::InvalidJson(
            "computed digest is not 64-hex".into(),
        ));
    }

    Ok(AdmittedWorkflow {
        id,
        definition_json,
        payloads_json,
        digest,
        assets: sorted_assets,
    })
}

#[cfg(test)]
mod tests {
    use super::{is_compact_json, is_hex64, valid_asset_relative_path, valid_workflow_id};

    #[test]
    fn workflow_admission_predicates() {
        assert!(valid_workflow_id("good-name_1"));
        assert!(!valid_workflow_id("bad..name"));
        assert!(!valid_workflow_id("bad\0name"));
        assert!(is_hex64(&"a".repeat(64)));
        assert!(!is_hex64(&"A".repeat(64)));
        assert!(is_compact_json(r#"{"a":1}"#));
        assert!(!is_compact_json(r#"{ "a": 1 }"#));
        assert!(!is_compact_json("{"));
        assert!(valid_asset_relative_path("app..data/input.txt"));
        assert!(valid_asset_relative_path("image"));
        assert!(!valid_asset_relative_path("../escape"));
        assert!(!valid_asset_relative_path("a/../b"));
        assert!(!valid_asset_relative_path("/abs"));
        assert!(!valid_asset_relative_path("trail/"));
        assert!(!valid_asset_relative_path("a//b"));
        assert!(!valid_asset_relative_path("a\\b"));
        assert!(!valid_asset_relative_path("a\0b"));
    }
}
