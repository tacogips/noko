use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_pkg::integrity::{self, Metadata};
use noko_registry::{
    IntegrityStatus,
    catalog::{
        ResolveError, WorkflowCandidate, WorkflowQuery, WorkflowRank, WorkflowScope,
        resolve_workflow,
    },
};
use serde_json::{Value, json};

macro_rules! entry {
    ($name:literal, $kind:expr) => {
        AdapterEntry {
            module: "Runtime.PkgRegistryResolve",
            function: $name,
            kind: $kind,
        }
    };
}
macro_rules! helper {
    ($name:literal, $by:literal) => {
        entry!(
            $name,
            AdapterKind::Exempt(Exemption::ModelHelper { covered_by: $by })
        )
    };
}
macro_rules! hook {
    ($name:literal, $crate_name:literal, $item:literal, $why:literal) => {
        entry!(
            $name,
            AdapterKind::Exempt(Exemption::NeedsHook {
                crate_name: $crate_name,
                item: $item,
                why: $why
            })
        )
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    hook!(
        "peel",
        "noko-pkg",
        "install_plan::topology",
        "install_plan::topology and nested visit: the Rust algorithm uses depth-first traversal and validates a lockfile, whereas the model exposes a fuel-bounded graph peel and intermediate order. A thin hook to the whole algorithm does not expose the modeled intermediate operation; implementing it requires restructuring the production algorithm or proving an appropriate relation."
    ),
    entry!(
        "topoSort",
        AdapterKind::Relational {
            call: topo,
            relation: valid_topological_orders,
            why: "Rust depth-first and Lean ready-first traversal can choose different valid topological orders; a missing dependency and a cycle both map to cycleDetected"
        }
    ),
    entry!(
        "resolvePluginWorkflowId",
        AdapterKind::KnownDivergence {
            call: plugin_resolve,
            relation: plugin_relation,
            finding: "P9-DIV-RT-B-02: model uses caller exclusions and Rust uses fixed Apple prefixes",
            applies: plugin_diff
        }
    ),
    helper!("validOrder", "topoSort"),
    entry!(
        "verifyLockReplay",
        AdapterKind::Relational {
            call: lock_replay,
            relation: lock_replay_agrees,
            why: "The harness composes per-entry Rust digest checks, missing-package detection and first-error ordering; install_plan's locked replay verifier requires filesystem PackageInspection fixtures"
        }
    ),
    helper!("candidateLess", "resolveWorkflow"),
    helper!("chooseWorkflow", "resolveWorkflow"),
    helper!("workflowMatches", "resolveWorkflow"),
    entry!("resolveWorkflow", AdapterKind::Direct { call: resolve }),
    entry!(
        "frame",
        AdapterKind::KnownDivergence {
            call: frame,
            relation: frame_relation,
            finding: "P9-DIV-RT-B-01: Lean's framed list encoding differs from Rust's canonical v1 JSON metadata and fixed-width lengths",
            applies: frame_domain
        }
    ),
    entry!(
        "encodeFramedPackage",
        AdapterKind::KnownDivergence {
            call: package_frame,
            relation: package_relation,
            finding: "P9-DIV-RT-B-01: successful frame encodings differ",
            applies: package_diverges
        }
    ),
    helper!("fileBytes", "frame"),
    helper!("inventoryBytes", "frame"),
    hook!(
        "validShape",
        "noko-pkg",
        "noko_pkg::integrity::Metadata",
        "noko_pkg::integrity::Metadata: The Rust enum encodes valid shapes by construction and has no callable predicate accepting invalid shapes. A model-level predicate requires a new representation or validation decision."
    ),
    helper!("PluginScope.toNat", "resolvePluginWorkflowId"),
    helper!("SourceRank.toNat", "resolveWorkflow"),
    helper!("scopeAllows", "resolveWorkflow"),
    helper!("boolBytes", "frame"),
    helper!("shapeBytes", "frame"),
    helper!("optBytes", "frame"),
    helper!("encodeLP", "frame"),
    helper!("encodeFields", "frame"),
];
fn field<'a>(v: &'a Value, key: &str) -> Result<&'a Value, AdapterError> {
    v.get(key).ok_or_else(|| AdapterError::Decode(key.into()))
}
fn string<'a>(v: &'a Value, key: &str) -> Result<&'a str, AdapterError> {
    field(v, key)?
        .as_str()
        .ok_or_else(|| AdapterError::Decode(key.into()))
}
fn kind(v: &Value) -> Result<&str, AdapterError> {
    string(v, "kind")
}
fn variant(s: &str) -> Value {
    json!({"kind":s,"fields":{}})
}
fn candidate(v: &Value) -> Result<WorkflowCandidate, AdapterError> {
    let rank = match kind(field(v, "rank")?)? {
        "projectAuthored" => WorkflowRank::ProjectAuthored,
        "userAuthored" => WorkflowRank::UserAuthored,
        "projectPackage" => WorkflowRank::ProjectPackage,
        "userPackage" => WorkflowRank::UserPackage,
        "userMutable" => WorkflowRank::UserMutable,
        "other" => WorkflowRank::Direct,
        _ => return Err(AdapterError::Decode("rank".into())),
    };
    let active = match kind(field(v, "activation")?)? {
        "active" => true,
        "deactivated" => false,
        _ => return Err(AdapterError::Decode("activation".into())),
    };
    let integrity = match kind(field(v, "digestCheck")?)? {
        "verified" => IntegrityStatus::Verified,
        "mismatch" => IntegrityStatus::Mismatch,
        "unverified" => IntegrityStatus::Unverified,
        _ => return Err(AdapterError::Decode("digest".into())),
    };
    Ok(WorkflowCandidate {
        origin_id: string(v, "originId")?.into(),
        workflow_name: string(v, "workflowName")?.into(),
        rank,
        active,
        integrity,
    })
}
fn resolve(v: &Value) -> Result<Value, AdapterError> {
    let q = field(v, "query")?;
    let scope = match kind(field(q, "scope")?)? {
        "project" => WorkflowScope::Project,
        "user" => WorkflowScope::User,
        "auto" => WorkflowScope::Auto,
        _ => return Err(AdapterError::Decode("scope".into())),
    };
    let query = WorkflowQuery {
        scope,
        name: string(q, "targetName")?.into(),
        origin_id: None,
        include_deactivated: field(q, "includeDeactivated")?
            .as_bool()
            .ok_or_else(|| AdapterError::Decode("includeDeactivated".into()))?,
    };
    let raw = field(v, "candidates")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("candidates".into()))?;
    let candidates = raw.iter().map(candidate).collect::<Result<Vec<_>, _>>()?;
    match resolve_workflow(&query, &candidates) {
        Ok(winner) => {
            let index = candidates
                .iter()
                .position(|c| std::ptr::eq(c, winner))
                .ok_or_else(|| AdapterError::Rust("missing selected candidate".into()))?;
            Ok(json!({"kind":"resolved","fields":{"candidate":raw[index]}}))
        }
        Err(e) => Ok(variant(match e {
            ResolveError::NotFound => "notFound",
            ResolveError::WorkflowDeactivated => "deactivated",
            ResolveError::DigestMismatch => "digestMismatch",
            _ => {
                return Err(AdapterError::Rust(format!(
                    "unexpected resolution error: {e:?}"
                )));
            }
        })),
    }
}
// Inputs use canonical numeric JSON metadata and sorted distinct ASCII paths.
fn bytes(v: &Value) -> Result<Vec<u8>, AdapterError> {
    v.as_array()
        .ok_or_else(|| AdapterError::Decode("bytes".into()))?
        .iter()
        .map(|x| {
            x.as_str()
                .and_then(|s| s.parse::<u8>().ok())
                .ok_or_else(|| AdapterError::Decode("byte".into()))
        })
        .collect()
}
type FrameInput = (Metadata, Vec<u8>, Vec<u8>, Vec<integrity::PackageFile>);
fn metadata(v: &Value) -> Result<FrameInput, AdapterError> {
    let option = |key| -> Result<Option<Vec<u8>>, AdapterError> {
        let x = field(v, key)?;
        if x.is_null() {
            Ok(None)
        } else {
            Ok(Some(bytes(x)?))
        }
    };
    let w = option("workflow")?;
    let p = option("plugin")?;
    let value = |b: &Option<Vec<u8>>| -> Value {
        b.as_ref()
            .and_then(|x| serde_json::from_slice(x).ok())
            .unwrap_or(Value::Null)
    };
    let meta = match kind(field(v, "shape")?)? {
        "workflow" => Metadata::Workflow(value(&w)),
        "plugin" => Metadata::Plugin(value(&p)),
        "combined" => Metadata::Combined {
            workflow: value(&w),
            plugin: value(&p),
        },
        _ => return Err(AdapterError::Decode("shape".into())),
    };
    let mut files = Vec::new();
    for f in field(v, "files")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("files".into()))?
    {
        let path = String::from_utf8(bytes(field(f, "nfcPath")?)?)
            .map_err(|e| AdapterError::Decode(e.to_string()))?;
        // The oracle duplicate-path fixture uses empty paths; preserve equality while
        // supplying a valid path to Rust's duplicate-normalization check.
        let path = if path.is_empty() { "f0".into() } else { path };
        if !path.is_empty()
            && !path
                .bytes()
                .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-')
            || files
                .last()
                .is_some_and(|previous: &integrity::PackageFile| previous.path > path)
        {
            return Err(AdapterError::Domain("sorted distinct simple paths".into()));
        }
        files.push(integrity::PackageFile {
            path,
            executable: field(f, "execBit")?
                .as_bool()
                .ok_or_else(|| AdapterError::Decode("execBit".into()))?,
            content: bytes(field(f, "content")?)?,
        });
    }
    Ok((meta, w.unwrap_or_default(), p.unwrap_or_default(), files))
}
fn frame_domain(v: &Value) -> bool {
    metadata(v).is_ok()
}
fn frame(v: &Value) -> Result<Value, AdapterError> {
    let (metadata, _, _, files) = metadata(v)?;
    let result =
        integrity::frame(&metadata, &files).map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(json!(result.iter().map(u8::to_string).collect::<Vec<_>>()))
}
fn lp(out: &mut Vec<u64>, input: &[u64]) {
    out.push(input.len() as u64);
    out.extend(input);
}
fn frame_relation(v: &Value, rust: &Value, lean: &Value) -> bool {
    let Ok((metadata, w, p, files)) = metadata(v) else {
        return false;
    };
    let shape = match &metadata {
        Metadata::Workflow(_) => 0,
        Metadata::Plugin(_) => 1,
        Metadata::Combined { .. } => 2,
    };
    let mut inventory = vec![files.len() as u64];
    for file in &files {
        let mut encoded = Vec::new();
        lp(
            &mut encoded,
            &file.path.bytes().map(u64::from).collect::<Vec<_>>(),
        );
        lp(&mut encoded, &[u64::from(file.executable)]);
        lp(
            &mut encoded,
            &file
                .content
                .iter()
                .map(|&x| u64::from(x))
                .collect::<Vec<_>>(),
        );
        lp(&mut inventory, &encoded);
    }
    let mut model = Vec::new();
    lp(
        &mut model,
        &b"noko-pkg-sha256-v1\0"
            .iter()
            .map(|&x| u64::from(x))
            .collect::<Vec<_>>(),
    );
    lp(&mut model, &[shape]);
    let mut wo = vec![u64::from(!v["workflow"].is_null())];
    wo.extend(w.iter().map(|&x| u64::from(x)));
    lp(&mut model, &wo);
    let mut po = vec![u64::from(!v["plugin"].is_null())];
    po.extend(p.iter().map(|&x| u64::from(x)));
    lp(&mut model, &po);
    lp(&mut model, &inventory);
    let meta = match shape {
        0 => format!(
            "{{\"packageShape\":\"workflow\",\"workflowManifest\":{}}}",
            serde_json::from_slice::<Value>(&w).unwrap_or(Value::Null)
        ),
        1 => format!(
            "{{\"packageShape\":\"plugin\",\"pluginManifest\":{}}}",
            serde_json::from_slice::<Value>(&p).unwrap_or(Value::Null)
        ),
        _ => format!(
            "{{\"packageShape\":\"combined\",\"pluginManifest\":{},\"workflowManifest\":{}}}",
            serde_json::from_slice::<Value>(&p).unwrap_or(Value::Null),
            serde_json::from_slice::<Value>(&w).unwrap_or(Value::Null)
        ),
    };
    let mut actual = b"noko-pkg-sha256-v1\0meta\0".to_vec();
    actual.extend((meta.len() as u64).to_be_bytes());
    actual.extend(meta.as_bytes());
    actual.extend(b"files\0");
    actual.extend((files.len() as u64).to_be_bytes());
    for file in files {
        actual.extend(b"file\0");
        actual.extend((file.path.len() as u64).to_be_bytes());
        actual.extend(file.path.as_bytes());
        actual.push(u8::from(file.executable));
        actual.extend((file.content.len() as u64).to_be_bytes());
        actual.extend(file.content);
    }
    *lean == json!(model.iter().map(u64::to_string).collect::<Vec<_>>())
        && *rust == json!(actual.iter().map(u8::to_string).collect::<Vec<_>>())
}

fn strings(v: &Value, key: &str) -> Result<Vec<String>, AdapterError> {
    field(v, key)?
        .as_array()
        .ok_or_else(|| AdapterError::Decode(key.into()))?
        .iter()
        .map(|x| {
            x.as_str()
                .map(str::to_owned)
                .ok_or_else(|| AdapterError::Decode(key.into()))
        })
        .collect()
}
fn plugin_resolve(v: &Value) -> Result<Value, AdapterError> {
    use noko_registry::{
        PluginActionBinding,
        catalog::{PluginEntry, PluginScope, resolve_plugin},
    };
    let id = string(v, "workflowId")?;
    let mut entries = Vec::new();
    for e in field(v, "entries")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("entries".into()))?
    {
        let scope = match kind(field(e, "scope")?)? {
            "projectPlugin" => PluginScope::Project,
            "userPlugin" => PluginScope::User,
            "embeddedOfficial" => PluginScope::EmbeddedOfficial,
            _ => return Err(AdapterError::Decode("scope".into())),
        };
        let integrity = match kind(field(e, "digestCheck")?)? {
            "verified" => IntegrityStatus::Verified,
            "mismatch" => IntegrityStatus::Mismatch,
            "unverified" => IntegrityStatus::Unverified,
            _ => return Err(AdapterError::Decode("digest".into())),
        };
        let actions = field(e, "actions")?
            .as_array()
            .ok_or_else(|| AdapterError::Decode("actions".into()))?
            .iter()
            .map(|a| {
                Ok(PluginActionBinding {
                    plugin_id: string(a, "pluginId")?.into(),
                    action_name: string(a, "actionName")?.into(),
                    workflow_ids: strings(a, "workflowIds")?,
                    pinned_executable: string(a, "pinnedExecutable")?.into(),
                    host_scopes: strings(a, "hostScopes")?,
                })
            })
            .collect::<Result<Vec<_>, AdapterError>>()?;
        entries.push(PluginEntry {
            id: string(e, "id")?.into(),
            scope,
            enabled: field(e, "enabled")?
                .as_bool()
                .ok_or_else(|| AdapterError::Decode("enabled".into()))?,
            integrity,
            manifest_digest: [0; 32],
            actions,
        });
    }
    match resolve_plugin(id, &strings(v, "policyCeiling")?, &entries) {
        Ok(out) => Ok(
            json!({"kind":"resolved","fields":{"pluginId":out.plugin_id,"executable":out.action.pinned_executable.to_string_lossy(),"grantedScopes":out.effective_scopes}}),
        ),
        Err(e) => Ok(variant(match e {
            ResolveError::NotFound => "notFound",
            ResolveError::PluginDisabled => "pluginDisabled",
            ResolveError::DigestMismatch => "digestMismatch",
            ResolveError::AmbiguousBinding => "ambiguousBinding",
            ResolveError::ExcludedStandaloneOnly => "excludedStandaloneOnly",
            _ => {
                return Err(AdapterError::Rust(format!(
                    "unexpected plugin error: {e:?}"
                )));
            }
        })),
    }
}

fn lock_replay(v: &Value) -> Result<Value, AdapterError> {
    use noko_pkg::manifest::PackageKind;
    use noko_pkg::{
        lockfile::{LockEntry, LockSource},
        manifest::{INTEGRITY_FORMAT, ManifestIntegrity},
    };
    let actual = field(v, "actual")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("actual".into()))?;
    let locked = field(v, "locked")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("locked".into()))?;
    for e in locked {
        let name = string(e, "name")?;
        let digest = string(e, "expectedDigest")?;
        let mapped_digest = |s: &str| {
            let hash = ring::digest::digest(&ring::digest::SHA256, s.as_bytes());
            format!(
                "sha256:{}",
                hash.as_ref()
                    .iter()
                    .map(|b| format!("{b:02x}"))
                    .collect::<String>()
            )
        };
        let entry = LockEntry {
            name: name.into(),
            version: None,
            kind: PackageKind::Workflow,
            registry: None,
            branch: None,
            integrity: Some(ManifestIntegrity {
                algorithm: "sha256".into(),
                format: Some(INTEGRITY_FORMAT.into()),
                digest: mapped_digest(digest),
                signatures: None,
            }),
            checksum: None,
            checksum_algorithm: None,
            source: LockSource {
                kind: "Registry".into(),
                reference: None,
                git_revision: None,
                archive_digest_algorithm: None,
                archive_digest: None,
            },
            dependencies: Vec::new(),
            plugins: Vec::new(),
        };
        if entry.trusted_digest().is_err() {
            return Err(AdapterError::Domain(
                "expected digest must be lowercase SHA-256".into(),
            ));
        }
        let matches = actual
            .iter()
            .filter(|a| a.get("name").and_then(Value::as_str) == Some(name))
            .collect::<Vec<_>>();
        if matches.len() > 1 {
            return Err(AdapterError::Domain("unique actual package names".into()));
        }
        let err = if let Some(a) = matches.first() {
            if entry
                .verify_digest(&mapped_digest(string(a, "digest")?))
                .is_ok()
            {
                continue;
            }
            "digestMismatch"
        } else {
            "missingPackage"
        };
        return Ok(json!({"kind":"error","fields":{"error":variant(err)}}));
    }
    Ok(variant("ok"))
}

fn lock_replay_agrees(_: &Value, rust: &Value, lean: &Value) -> bool {
    rust == lean
}

fn package_frame(v: &Value) -> Result<Value, AdapterError> {
    let shape = kind(field(v, "shape")?)?;
    let w = !field(v, "workflow")?.is_null();
    let p = !field(v, "plugin")?.is_null();
    let files = field(v, "files")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("files".into()))?;
    let duplicate = files.iter().enumerate().any(|(i, a)| {
        files
            .iter()
            .skip(i + 1)
            .any(|b| a["nfcPath"] == b["nfcPath"])
    });
    if duplicate {
        let (meta, _, _, parsed) = metadata(v)?;
        if matches!(
            integrity::frame(&meta, &parsed),
            Err(integrity::IntegrityError::DuplicateNormalizedPath { .. })
        ) {
            return Ok(
                json!({"kind":"error","fields":{"value":variant("duplicateNormalizedPath")}}),
            );
        }
        return Err(AdapterError::Rust(
            "expected duplicate path rejection".into(),
        ));
    }
    if !matches!(
        (shape, w, p),
        ("workflow", true, false) | ("plugin", false, true) | ("combined", true, true)
    ) {
        if !w && !p {
            let manifests = noko_pkg::manifest::PackageManifests {
                workflow: None,
                plugin: None,
            };
            return match Metadata::from_manifests(&manifests) {
                Err(integrity::IntegrityError::Manifest(
                    noko_pkg::manifest::ManifestError::InvalidManifest(message),
                )) if message == "package manifest missing" => Ok(
                    json!({"kind":"error","fields":{"value":variant("missingManifestForShape")}}),
                ),
                Err(error) => Err(AdapterError::Rust(error.to_string())),
                Ok(_) => Err(AdapterError::Rust(
                    "expected missing manifest rejection".into(),
                )),
            };
        }
        return Err(AdapterError::Domain("shape and manifests disagree".into()));
    }

    let (meta, _, _, files) = metadata(v)?;
    match integrity::frame(&meta, &files) {
        Ok(data) => Ok(
            json!({"kind":"ok","fields":{"value":data.iter().map(u8::to_string).collect::<Vec<_>>()}}),
        ),
        Err(integrity::IntegrityError::DuplicateNormalizedPath { .. }) => {
            Ok(json!({"kind":"error","fields":{"value":variant("duplicateNormalizedPath")}}))
        }
        Err(e) => Err(AdapterError::Rust(e.to_string())),
    }
}
fn package_diverges(v: &Value) -> bool {
    let Some(files) = v["files"].as_array() else {
        return false;
    };
    let duplicate = files.iter().enumerate().any(|(i, a)| {
        files
            .iter()
            .skip(i + 1)
            .any(|b| a["nfcPath"] == b["nfcPath"])
    });
    let shape = kind(&v["shape"]).unwrap_or("");
    !duplicate
        && matches!(
            (shape, !v["workflow"].is_null(), !v["plugin"].is_null()),
            ("workflow", true, false) | ("plugin", false, true) | ("combined", true, true)
        )
}
fn package_relation(v: &Value, rust: &Value, lean: &Value) -> bool {
    match (rust.pointer("/fields/value"), lean.pointer("/fields/value")) {
        (Some(r), Some(l))
            if rust.get("kind").and_then(Value::as_str) == Some("ok")
                && lean.get("kind").and_then(Value::as_str) == Some("ok") =>
        {
            frame_relation(v, r, l)
        }
        _ => false,
    }
}

fn plugin_diff(v: &Value) -> bool {
    let id = v["workflowId"].as_str().unwrap_or("");
    let model_excludes = v["excludedAppleIds"]
        .as_array()
        .is_some_and(|xs| xs.iter().any(|x| x.as_str() == Some(id)));
    let rust_excludes = id.starts_with("noko/apple-") || id.starts_with("riela/apple-");
    model_excludes != rust_excludes
}
fn plugin_relation(v: &Value, rust: &Value, lean: &Value) -> bool {
    let id = v["workflowId"].as_str().unwrap_or("");
    if id.starts_with("noko/apple-") || id.starts_with("riela/apple-") {
        *rust == variant("excludedStandaloneOnly") && lean != rust
    } else {
        *lean == variant("excludedStandaloneOnly") && lean != rust
    }
}

fn topo(v: &Value) -> Result<Value, AdapterError> {
    use noko_pkg::{
        install_plan::{PlanError, plan_upsert},
        lockfile::{LockEntry, LockFile, LockSource},
        manifest::PackageKind,
    };
    let graph = field(v, "graph")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("graph".into()))?;
    let mut lock = LockFile::default();
    for node in graph {
        let name = string(node, "name")?.to_owned();
        let entry = LockEntry {
            name: name.clone(),
            version: None,
            kind: PackageKind::Workflow,
            registry: None,
            branch: None,
            integrity: None,
            checksum: None,
            checksum_algorithm: None,
            source: LockSource {
                kind: "Registry".into(),
                reference: None,
                git_revision: None,
                archive_digest_algorithm: None,
                archive_digest: None,
            },
            dependencies: strings(node, "dependencies")?,
            plugins: Vec::new(),
        };
        if lock.packages.insert(name, entry).is_some() {
            return Err(AdapterError::Domain("unique names".into()));
        }
    }
    match plan_upsert(&lock, &[]) {
        Ok(plan) => Ok(json!({"kind":"ok","fields":{"value":plan.order}})),
        Err(PlanError::Missing { .. } | PlanError::Cycle(_)) => {
            Ok(json!({"kind":"error","fields":{"value":variant("cycleDetected")}}))
        }
        Err(e) => Err(AdapterError::Rust(e.to_string())),
    }
}
fn valid_topological_orders(v: &Value, rust: &Value, lean: &Value) -> bool {
    if rust["kind"] == "error" || lean["kind"] == "error" {
        return rust == lean;
    }
    let Some(graph) = v["graph"].as_array() else {
        return false;
    };
    let valid = |out: &Value| {
        let Some(order) = out.pointer("/fields/value").and_then(Value::as_array) else {
            return false;
        };
        if order.len() != graph.len() {
            return false;
        };
        graph.iter().all(|node| {
            let name = &node["name"];
            let Some(i) = order.iter().position(|x| x == name) else {
                return false;
            };
            node["dependencies"].as_array().is_some_and(|deps| {
                deps.iter()
                    .all(|dep| order.iter().position(|x| x == dep).is_some_and(|j| j < i))
            })
        })
    };
    valid(rust) && valid(lean)
}
