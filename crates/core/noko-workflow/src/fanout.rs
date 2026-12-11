//! Deterministic fanout dependency and JSON pointer helpers.

use std::collections::{BTreeMap, BTreeSet};

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use thiserror::Error;

/// A fanout branch identifier.
pub type BranchId = String;

/// Branch and its prerequisite branch identifiers.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Branch {
    pub id: BranchId,
    #[serde(default)]
    pub depends_on: Vec<BranchId>,
}

/// Failure policy for a fanout wave.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum FanoutFailurePolicy {
    FailFast,
    CollectAll,
    CollectPartial,
}

/// Result order for joined branches.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum FanoutResultOrder {
    Input,
}

/// Workspace sharing mode.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum FanoutWriteOwnershipMode {
    ReadOnly,
    DisjointPaths,
    SharedWorkspace,
    IsolatedWorkspace,
}

/// Workspace write ownership declaration.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct FanoutWriteOwnership {
    pub mode: FanoutWriteOwnershipMode,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub paths: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub directories: Vec<String>,
}

/// JSON pointers used to select dependency-ready branch waves.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct FanoutDependencies {
    pub branch_id_from: String,
    pub depends_on_from: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub completed_branch_ids_from: Option<String>,
}

/// Change evidence input pointers and inline observation bound.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct FanoutChangeTracking {
    pub paths_from: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub artifact_roots_from: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub observation_inline_limit: Option<u64>,
}

/// Authored fanout input and dependency declaration.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FanoutDeclaration {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub join_step_id: Option<crate::model::StepId>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub items_from: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_from: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub item_variable: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub branches: Vec<Branch>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub concurrency: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub failure_policy: Option<FanoutFailurePolicy>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result_order: Option<FanoutResultOrder>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub write_ownership: Option<FanoutWriteOwnership>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dependencies: Option<FanoutDependencies>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub change_tracking: Option<FanoutChangeTracking>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub include_step_outputs: Vec<crate::model::StepId>,
    #[serde(flatten)]
    pub attributes: Map<String, Value>,
}

/// Caller-provided path and content-identity snapshot.
pub type ChangeSnapshot = BTreeMap<String, String>;

/// Deterministically ordered changes between two snapshots.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChangeEvidence {
    pub added: Vec<String>,
    pub modified: Vec<String>,
    pub removed: Vec<String>,
}

/// Reduce two immutable snapshots without reading the filesystem.
#[must_use]
pub fn reduce_changes(before: &ChangeSnapshot, after: &ChangeSnapshot) -> ChangeEvidence {
    let mut result = ChangeEvidence::default();
    for (path, digest) in after {
        match before.get(path) {
            None => result.added.push(path.clone()),
            Some(previous) if previous != digest => result.modified.push(path.clone()),
            Some(_) => {}
        }
    }
    for path in before.keys() {
        if !after.contains_key(path) {
            result.removed.push(path.clone());
        }
    }
    result
}

/// Invalid fanout input.
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum FanoutError {
    #[error("invalid JSON pointer")]
    InvalidPointer,
    #[error("JSON pointer target does not exist")]
    MissingPointer,
    #[error("fanout items must be an array")]
    ItemsNotArray,
    #[error("fanout context pointer exceeds its byte limit")]
    ContextPointerTooLong,
    #[error("fanout context exceeds its byte limit")]
    ContextTooLarge,
    #[error("duplicate branch id: {0}")]
    DuplicateBranch(String),
    #[error("unknown branch dependency: {0}")]
    UnknownDependency(String),
    #[error("branch dependencies contain a cycle")]
    CyclicDependencies,
    #[error("fanout dependencies and branches are mutually exclusive")]
    AmbiguousBranches,
    #[error("invalid fanout item variable {name:?}: {reason}")]
    InvalidItemVariable { name: String, reason: String },
    #[error("duplicate included step output: {0}")]
    DuplicateStepOutput(String),
    #[error("unsupported fanout field")]
    UnsupportedField,
    #[error("fanout concurrency must be positive")]
    InvalidConcurrency,
    #[error("isolated fanout workspaces are unsupported")]
    IsolatedWorkspace,
    #[error("invalid fanout write path")]
    InvalidWritePath,
    #[error("fanout write paths overlap")]
    OverlappingWritePaths,
    #[error("invalid fanout change tracking bound")]
    InvalidObservationLimit,
    #[error("fanout requires a group id and items pointer")]
    MissingDeclaration,
}

/// Validate fanout pointers, concurrency and the complete branch dependency graph.
pub fn validate_declaration(decl: &FanoutDeclaration) -> Result<(), FanoutError> {
    if !decl.attributes.is_empty() {
        return Err(FanoutError::UnsupportedField);
    }
    if decl.concurrency == Some(0) {
        return Err(FanoutError::InvalidConcurrency);
    }
    if decl
        .group_id
        .as_ref()
        .is_none_or(|value| value.trim().is_empty())
        || decl.items_from.is_none()
    {
        return Err(FanoutError::MissingDeclaration);
    }
    if let Some(pointer) = &decl.items_from {
        validate_pointer(pointer)?;
    }
    if let Some(pointer) = &decl.context_from {
        if pointer.len() > 1024 {
            return Err(FanoutError::ContextPointerTooLong);
        }
        validate_pointer(pointer)?;
    }
    if let Some(variable) = &decl.item_variable {
        let mut bytes = variable.bytes();
        let reason = if variable.len() > 64 {
            Some("must be at most 64 bytes")
        } else if !bytes
            .next()
            .is_some_and(|b| b.is_ascii_alphabetic() || b == b'_')
            || !bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_')
        {
            Some("must be an ASCII identifier")
        } else if matches!(variable.as_str(), "fanout" | "stepOutputs") {
            Some("name is reserved")
        } else {
            None
        };
        if let Some(reason) = reason {
            return Err(FanoutError::InvalidItemVariable {
                name: variable.clone(),
                reason: reason.into(),
            });
        }
    }
    let mut outputs = BTreeSet::new();
    for id in &decl.include_step_outputs {
        if !outputs.insert(id) {
            return Err(FanoutError::DuplicateStepOutput(id.to_string()));
        }
    }
    if let Some(dependencies) = &decl.dependencies {
        if !decl.branches.is_empty() {
            return Err(FanoutError::AmbiguousBranches);
        }
        validate_pointer(&dependencies.branch_id_from)?;
        validate_pointer(&dependencies.depends_on_from)?;
        if let Some(pointer) = &dependencies.completed_branch_ids_from {
            validate_pointer(pointer)?;
        }
    }
    if let Some(tracking) = &decl.change_tracking {
        validate_pointer(&tracking.paths_from)?;
        if let Some(pointer) = &tracking.artifact_roots_from {
            validate_pointer(pointer)?;
        }
        if tracking
            .observation_inline_limit
            .is_some_and(|value| value > 10_000)
        {
            return Err(FanoutError::InvalidObservationLimit);
        }
    }
    if let Some(ownership) = &decl.write_ownership
        && ownership.mode == FanoutWriteOwnershipMode::DisjointPaths
    {
        normalized_write_paths(ownership)?;
    }
    select_wave(&decl.branches, &BTreeSet::new())?;
    Ok(())
}

/// Validate and normalize the entries of a disjoint write declaration.
///
/// Disjoint ownership is advisory unless change tracking is enabled.
pub fn normalized_write_paths(
    ownership: &FanoutWriteOwnership,
) -> Result<Vec<String>, FanoutError> {
    let mut paths = Vec::new();
    for raw in ownership.paths.iter().chain(&ownership.directories) {
        if raw.is_empty()
            || raw.starts_with('/')
            || raw.contains('\\')
            || raw.split('/').any(|part| part == "." || part == "..")
        {
            return Err(FanoutError::InvalidWritePath);
        }
        let normalized = raw
            .split('/')
            .filter(|part| !part.is_empty())
            .collect::<Vec<_>>()
            .join("/");
        if normalized.is_empty() {
            return Err(FanoutError::InvalidWritePath);
        }
        paths.push(normalized);
    }
    if paths.is_empty() {
        return Err(FanoutError::InvalidWritePath);
    }
    paths.sort();
    let mut seen = BTreeSet::new();
    for path in &paths {
        if !seen.insert(path.as_str())
            || path
                .match_indices('/')
                .any(|(index, _)| seen.contains(&path[..index]))
        {
            return Err(FanoutError::OverlappingWritePaths);
        }
    }
    Ok(paths)
}

/// Resolve the branch items pointer and require an array.
pub fn extract_items<'a>(value: &'a Value, pointer: &str) -> Result<&'a [Value], FanoutError> {
    extract_pointer(value, pointer)?
        .as_array()
        .map(Vec::as_slice)
        .ok_or(FanoutError::ItemsNotArray)
}

struct CappedCounter(usize);
impl std::io::Write for CappedCounter {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        self.0 = self.0.saturating_add(bytes.len());
        if self.0 > 8 * 1024 * 1024 {
            return Err(std::io::Error::other("context too large"));
        }
        Ok(bytes.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// Resolve bounded context as required by fanout admission.
pub fn extract_context<'a>(value: &'a Value, pointer: &str) -> Result<&'a Value, FanoutError> {
    if pointer.len() > 1024 {
        return Err(FanoutError::ContextPointerTooLong);
    }
    let context = extract_pointer(value, pointer)?;
    serde_json::to_writer(&mut CappedCounter(0), context)
        .map_err(|_| FanoutError::ContextTooLarge)?;
    Ok(context)
}

/// Resolve an RFC 6901 JSON pointer, rejecting malformed escape sequences.
pub fn extract_pointer<'a>(value: &'a Value, pointer: &str) -> Result<&'a Value, FanoutError> {
    validate_pointer(pointer)?;
    if pointer.is_empty() {
        return Ok(value);
    }
    value.pointer(pointer).ok_or(FanoutError::MissingPointer)
}

pub(crate) fn validate_pointer(pointer: &str) -> Result<(), FanoutError> {
    if pointer.is_empty() {
        return Ok(());
    }
    if !pointer.starts_with('/') {
        return Err(FanoutError::InvalidPointer);
    }
    let mut rest = pointer.chars();
    while let Some(ch) = rest.next() {
        if ch == '~' && !matches!(rest.next(), Some('0' | '1')) {
            return Err(FanoutError::InvalidPointer);
        }
    }
    Ok(())
}

/// Return ready branches in declaration order, after validating the full DAG.
pub fn select_wave(
    branches: &[Branch],
    completed: &BTreeSet<BranchId>,
) -> Result<Vec<BranchId>, FanoutError> {
    let mut all = BTreeMap::new();
    for branch in branches {
        if all.insert(&branch.id, branch).is_some() {
            return Err(FanoutError::DuplicateBranch(branch.id.clone()));
        }
    }
    for branch in branches {
        for dependency in &branch.depends_on {
            if !all.contains_key(dependency) {
                return Err(FanoutError::UnknownDependency(dependency.clone()));
            }
        }
    }
    let mut visited = BTreeSet::new();
    loop {
        let previous = visited.len();
        for branch in branches {
            if branch.depends_on.iter().all(|id| visited.contains(id)) {
                visited.insert(branch.id.clone());
            }
        }
        if visited.len() == branches.len() {
            break;
        }
        if visited.len() == previous {
            return Err(FanoutError::CyclicDependencies);
        }
    }
    Ok(branches
        .iter()
        .filter(|branch| {
            !completed.contains(&branch.id)
                && branch.depends_on.iter().all(|id| completed.contains(id))
        })
        .map(|branch| branch.id.clone())
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    fn declaration() -> FanoutDeclaration {
        FanoutDeclaration {
            group_id: Some("group".into()),
            items_from: Some("/items".into()),
            ..Default::default()
        }
    }

    #[test]
    fn dependencies_and_branches_are_exclusive() {
        let mut decl = declaration();
        decl.dependencies = Some(FanoutDependencies {
            branch_id_from: "/id".into(),
            depends_on_from: "/deps".into(),
            completed_branch_ids_from: None,
        });
        assert!(validate_declaration(&decl).is_ok());
        decl.branches.push(Branch {
            id: "a".into(),
            depends_on: vec![],
        });
        assert_eq!(
            validate_declaration(&decl),
            Err(FanoutError::AmbiguousBranches)
        );
    }

    #[test]
    fn item_variable_requires_safe_identifier() {
        let mut decl = declaration();
        for variable in [
            "",
            "1item",
            "with-dash",
            "é",
            "fanout",
            "stepOutputs",
            &"a".repeat(65),
        ] {
            decl.item_variable = Some(variable.into());
            let Err(FanoutError::InvalidItemVariable { name, reason }) =
                validate_declaration(&decl)
            else {
                panic!("expected invalid item variable: {variable}");
            };
            assert_eq!(name, variable);
            assert!(!reason.is_empty());
        }
        for variable in ["_", "item2", &"a".repeat(64)] {
            decl.item_variable = Some(variable.into());
            assert!(validate_declaration(&decl).is_ok(), "{variable}");
        }
    }

    #[test]
    fn duplicate_step_outputs_are_rejected() {
        let mut decl = declaration();
        decl.include_step_outputs = vec![
            crate::model::StepId::new("one").unwrap(),
            crate::model::StepId::new("one").unwrap(),
        ];
        assert_eq!(
            validate_declaration(&decl),
            Err(FanoutError::DuplicateStepOutput("one".into()))
        );
    }

    #[test]
    fn ownership_rejects_unsafe_and_overlapping_paths() {
        let declaration = |paths: Vec<&str>| FanoutDeclaration {
            group_id: Some("group".into()),
            items_from: Some("/items".into()),
            write_ownership: Some(FanoutWriteOwnership {
                mode: FanoutWriteOwnershipMode::DisjointPaths,
                paths: paths.into_iter().map(str::to_owned).collect(),
                directories: vec![],
            }),
            ..Default::default()
        };
        assert!(validate_declaration(&declaration(vec!["a", "b"])).is_ok());
        assert_eq!(
            validate_declaration(&declaration(vec!["../escape"])),
            Err(FanoutError::InvalidWritePath)
        );
        assert_eq!(
            validate_declaration(&declaration(vec!["a", "a/b"])),
            Err(FanoutError::OverlappingWritePaths)
        );
        assert!(validate_declaration(&declaration(vec!["a", "ab"])).is_ok());
        assert_eq!(
            validate_declaration(&declaration(vec!["a", "a-b", "a/b"])),
            Err(FanoutError::OverlappingWritePaths)
        );
        for path in ["", ".", "..", "a/./b", "a/../b", "/absolute", "a\\b"] {
            assert_eq!(
                validate_declaration(&declaration(vec![path])),
                Err(FanoutError::InvalidWritePath),
                "{path}"
            );
        }
        assert_eq!(
            validate_declaration(&declaration(vec![])),
            Err(FanoutError::InvalidWritePath)
        );
        assert_eq!(
            validate_declaration(&declaration(vec!["a//b", "a/b/"])),
            Err(FanoutError::OverlappingWritePaths)
        );
        let ownership = declaration(vec!["z", "a//b"]).write_ownership.unwrap();
        assert_eq!(
            normalized_write_paths(&ownership).unwrap(),
            vec!["a/b", "z"]
        );
    }
    #[test]
    fn snapshot_reduction_is_stable() {
        let before = ChangeSnapshot::from([("a".into(), "1".into()), ("b".into(), "2".into())]);
        let after = ChangeSnapshot::from([("a".into(), "3".into()), ("c".into(), "4".into())]);
        let changes = reduce_changes(&before, &after);
        assert_eq!(changes.added, vec!["c"]);
        assert_eq!(changes.modified, vec!["a"]);
        assert_eq!(changes.removed, vec!["b"]);
    }

    #[test]
    fn escaped_pointers_and_invalid_escape() {
        let data = json!({"a/b": {"~": 4}});
        assert_eq!(extract_pointer(&data, "/a~1b/~0"), Ok(&json!(4)));
        assert_eq!(
            extract_pointer(&data, "/a~2b"),
            Err(FanoutError::InvalidPointer)
        );
        assert_eq!(
            extract_items(&data, "/a~1b"),
            Err(FanoutError::ItemsNotArray)
        );
        assert_eq!(
            extract_context(&data, &"x".repeat(1025)),
            Err(FanoutError::ContextPointerTooLong)
        );
        let oversized = json!("a".repeat(8 * 1024 * 1024));
        assert_eq!(
            extract_context(&oversized, ""),
            Err(FanoutError::ContextTooLarge)
        );
    }

    #[test]
    fn waves_and_cycles() {
        let branches = vec![
            Branch {
                id: "a".into(),
                depends_on: vec![],
            },
            Branch {
                id: "b".into(),
                depends_on: vec!["a".into()],
            },
        ];
        assert_eq!(
            select_wave(&branches, &BTreeSet::new()),
            Ok(vec!["a".into()])
        );
        assert_eq!(
            select_wave(&branches, &BTreeSet::from(["a".into()])),
            Ok(vec!["b".into()])
        );
        let cycle = vec![
            Branch {
                id: "a".into(),
                depends_on: vec!["b".into()],
            },
            Branch {
                id: "b".into(),
                depends_on: vec!["a".into()],
            },
        ];
        assert_eq!(
            select_wave(&cycle, &BTreeSet::new()),
            Err(FanoutError::CyclicDependencies)
        );
    }
}
