//! SQLite-free memory orchestration contracts and selection helpers.

use std::{
    collections::{BTreeMap, HashMap},
    path::{Component, Path},
};

use noko_fsafe::Root;
use noko_workflow::model::MemoryDeclaration;
use serde_json::Value;

/// Host-provided memory operations; an implementation may delegate to noko-memory.
pub trait RunnerMemoryStore: Send + Sync {
    /// Register a declaration before saving its associated records.
    fn register_metadata(&self, root: &Root, memory: &MemoryDeclaration) -> Result<(), String>;
    /// Persist a prepared inbox or outbox record for one memory.
    fn save(&self, root: &Root, memory_id: &str, record: &Value) -> Result<(), String>;
}

/// Merge higher-priority layers first, filling only absent fields.
#[must_use]
pub fn effective_node_memories(layers: [&[MemoryDeclaration]; 4]) -> Vec<MemoryDeclaration> {
    let mut result: Vec<MemoryDeclaration> = Vec::new();
    let mut indices = HashMap::new();
    for declaration in layers.into_iter().flatten() {
        if let Some(&index) = indices.get(declaration.id.as_str()) {
            let current: &mut MemoryDeclaration = &mut result[index];
            if current.description.is_none() {
                current.description.clone_from(&declaration.description);
            }
            if current.purpose.is_none() {
                current.purpose.clone_from(&declaration.purpose);
            }
            if current.data_schema.is_none() {
                current.data_schema.clone_from(&declaration.data_schema);
            }
            if current.scope.is_none() {
                current.scope.clone_from(&declaration.scope);
            }
            if current.default_limit.is_none() {
                current.default_limit = declaration.default_limit;
            }
            if current.history_retention.is_none() {
                current.history_retention = declaration.history_retention;
            }
        } else {
            indices.insert(declaration.id.as_str(), result.len());
            result.push(declaration.clone());
        }
    }
    result
}

/// Avoid recording the memory plugins' own work recursively.
#[must_use]
pub fn is_memory_plugin_excluded(plugin_id: &str) -> bool {
    let name = ["noko/", "vemna/", "riela/"]
        .iter()
        .find_map(|prefix| plugin_id.strip_prefix(prefix))
        .unwrap_or(plugin_id);
    matches!(
        name,
        "chat-persona-memory-read"
            | "chat-persona-memory-write"
            | "memory-save"
            | "memory-update"
            | "memory-load"
            | "memory-search"
    )
}

/// Bound untrusted memory values to depth 6, 20 array items and 2,000 characters.
#[must_use]
pub fn sanitize_memory_value(value: &Value) -> Value {
    fn visit(value: &Value, depth: usize) -> Value {
        match value {
            Value::Array(_) | Value::Object(_) if depth >= 6 => Value::Null,
            Value::Array(items) => {
                Value::Array(items.iter().take(20).map(|v| visit(v, depth + 1)).collect())
            }
            Value::Object(items) => Value::Object(
                items
                    .iter()
                    .take(20)
                    .map(|(k, v)| (k.clone(), visit(v, depth + 1)))
                    .collect(),
            ),
            Value::String(value) => Value::String(value.chars().take(2_000).collect()),
            _ => value.clone(),
        }
    }
    visit(value, 0)
}

/// Root inputs in descending order of priority.
pub struct MemoryRootInputs<'a> {
    pub request: Option<&'a str>,
    pub workflow_input: Option<&'a str>,
    pub variables: Option<&'a str>,
    pub environment: &'a BTreeMap<String, String>,
}

#[derive(Debug, thiserror::Error)]
pub enum MemoryRootError {
    #[error("memory root is outside the workspace or traverses a symbolic link")]
    PolicyBlocked,
    #[error("cannot safely open memory root: {0}")]
    Root(#[from] noko_fsafe::FsafeError),
}

/// Select and open an existing memory directory beneath a pinned workspace.
/// The returned descriptor must be used for all memory I/O.
pub fn resolve_memory_root(
    workspace: &Path,
    inputs: &MemoryRootInputs<'_>,
) -> Result<Root, MemoryRootError> {
    let workspace_root = Root::open(workspace, false, None)?;
    let workspace_path = workspace_root.stable_path()?;
    let chosen = inputs
        .request
        .or(inputs.workflow_input)
        .or(inputs.variables)
        .or_else(|| {
            inputs
                .environment
                .get("NOKO_MEMORY_ROOT")
                .map(String::as_str)
        })
        .or_else(|| {
            inputs
                .environment
                .get("VEMNA_MEMORY_ROOT")
                .map(String::as_str)
        })
        .or_else(|| {
            inputs
                .environment
                .get("RIELA_MEMORY_ROOT")
                .map(String::as_str)
        })
        .unwrap_or(".noko/memory");
    let chosen = Path::new(chosen);
    let relative = if chosen.is_absolute() {
        chosen
            .strip_prefix(&workspace_path)
            .map_err(|_| MemoryRootError::PolicyBlocked)?
    } else {
        chosen
    };
    for component in relative.components() {
        if !matches!(component, Component::Normal(_) | Component::CurDir) {
            return Err(MemoryRootError::PolicyBlocked);
        }
    }
    let relative = relative.to_str().ok_or(MemoryRootError::PolicyBlocked)?;
    workspace_root
        .open_dir(relative)
        .map_err(MemoryRootError::from)
}

/// Write records only when at least one non-excluded memory is configured.
pub fn record_for_memories(
    store: &dyn RunnerMemoryStore,
    root: &Root,
    memories: &[MemoryDeclaration],
    plugin_id: Option<&str>,
    record: &Value,
) -> Result<(), String> {
    if plugin_id.is_some_and(is_memory_plugin_excluded) {
        return Ok(());
    }
    for memory in memories {
        store.register_metadata(root, memory)?;
        store.save(root, &memory.id, record)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    fn decl(id: &str) -> MemoryDeclaration {
        MemoryDeclaration {
            id: id.into(),
            description: None,
            purpose: None,
            data_schema: None,
            scope: None,
            default_limit: None,
            history_retention: None,
        }
    }
    #[test]
    fn merges_only_missing_fields_and_keeps_first_order() {
        let mut a = decl("a");
        a.description = Some("first".into());
        let mut lower = decl("a");
        lower.description = Some("later".into());
        lower.purpose = Some("fill".into());
        let high = [a, decl("b")];
        let low = [lower, decl("c")];
        let merged = effective_node_memories([&high, &low, &[], &[]]);
        assert_eq!(
            merged.iter().map(|x| x.id.as_str()).collect::<Vec<_>>(),
            ["a", "b", "c"]
        );
        assert_eq!(merged[0].description.as_deref(), Some("first"));
        assert_eq!(merged[0].purpose.as_deref(), Some("fill"));
    }
    #[test]
    fn excludes_only_known_plugins_and_bounds_values() {
        for prefix in ["", "noko/", "vemna/", "riela/"] {
            for name in [
                "chat-persona-memory-read",
                "chat-persona-memory-write",
                "memory-save",
                "memory-update",
                "memory-load",
                "memory-search",
            ] {
                assert!(is_memory_plugin_excluded(&format!("{prefix}{name}")));
            }
        }
        assert!(!is_memory_plugin_excluded("other/memory-save"));
        let value = Value::String("あ".repeat(2100));
        assert_eq!(
            sanitize_memory_value(&value)
                .as_str()
                .unwrap()
                .chars()
                .count(),
            2000
        );
        assert_eq!(
            sanitize_memory_value(&serde_json::json!(vec![0; 30]))
                .as_array()
                .unwrap()
                .len(),
            20
        );
        let object: serde_json::Map<String, Value> =
            (0..30).map(|i| (format!("key{i}"), Value::Null)).collect();
        assert_eq!(
            sanitize_memory_value(&Value::Object(object))
                .as_object()
                .unwrap()
                .len(),
            20
        );
    }
    #[test]
    fn selects_root_precedence_and_rejects_parent_traversal() {
        let tmp = tempfile::tempdir().unwrap();
        std::fs::create_dir(tmp.path().join("req")).unwrap();
        std::fs::create_dir(tmp.path().join("env")).unwrap();
        let env = BTreeMap::from([("NOKO_MEMORY_ROOT".into(), "env".into())]);
        let mut input = MemoryRootInputs {
            request: Some("req"),
            workflow_input: Some("workflow"),
            variables: Some("var"),
            environment: &env,
        };
        assert_eq!(
            resolve_memory_root(tmp.path(), &input)
                .unwrap()
                .stable_path()
                .unwrap(),
            tmp.path().canonicalize().unwrap().join("req")
        );
        input.request = Some("../escape");
        assert!(matches!(
            resolve_memory_root(tmp.path(), &input),
            Err(MemoryRootError::PolicyBlocked)
        ));
        input.request = None;
        input.workflow_input = None;
        input.variables = None;
        assert_eq!(
            resolve_memory_root(tmp.path(), &input)
                .unwrap()
                .stable_path()
                .unwrap(),
            tmp.path().canonicalize().unwrap().join("env")
        );
    }
    #[cfg(unix)]
    #[test]
    fn rejects_symlinked_root_and_keeps_open_root_pinned() {
        use std::os::unix::fs::symlink;
        let workspace = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        std::fs::create_dir(workspace.path().join("memory")).unwrap();
        let env = BTreeMap::new();
        let input = MemoryRootInputs {
            request: Some("memory"),
            workflow_input: None,
            variables: None,
            environment: &env,
        };
        let root = resolve_memory_root(workspace.path(), &input).unwrap();
        std::fs::rename(
            workspace.path().join("memory"),
            workspace.path().join("moved"),
        )
        .unwrap();
        symlink(outside.path(), workspace.path().join("memory")).unwrap();
        assert!(resolve_memory_root(workspace.path(), &input).is_err());
        root.write_atomic("record.json", b"safe", 0o600).unwrap();
        assert_eq!(
            std::fs::read(workspace.path().join("moved/record.json")).unwrap(),
            b"safe"
        );
        assert!(!outside.path().join("record.json").exists());
    }
}
