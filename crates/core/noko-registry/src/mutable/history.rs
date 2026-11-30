//! Restartable, transaction-bound mutable workflow history.
use crate::wfhistory::{
    identity::{BundleIdentity, HistoryScope, HistorySourceKind},
    inventory::{InventoryError, inventory},
    snapshots::{
        SnapshotError, SnapshotStore, preflight_bundle_storage, verify_captured_bundle,
        verify_storage_parent,
    },
};
use noko_fsafe::{FileKind, FsafeError, Root, SyncMode, current_euid};
use serde::{Deserialize, Serialize};
use std::path::{Component, Path};

/// Mutable workflow history capture failure.
#[derive(Debug, thiserror::Error)]
pub enum HistoryError {
    #[error(transparent)]
    Filesystem(#[from] FsafeError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Inventory(#[from] InventoryError),
    #[error(transparent)]
    Snapshot(#[from] SnapshotError),
    #[error("invalid mutable history identity or location")]
    Invalid,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Location {
    schema_version: u32,
    workflow_id: String,
    ownership_root: String,
    relative_history_root: String,
}

/// Durable binding for the selected per-workflow history directory.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct HistoryBinding {
    relative_history_root: String,
    device: u64,
    inode: u64,
}

impl HistoryBinding {
    // A directory created after publication may have any u64 device and inode.
    pub(super) fn maximum_size(relative_history_root: &str) -> Self {
        Self {
            relative_history_root: relative_history_root.into(),
            device: u64::MAX,
            inode: u64::MAX,
        }
    }
}

/// Read the existing first-writer location without creating or repairing directories.
pub(super) fn selected_binding(
    history_home: &Path,
    registry_directory: &Path,
    state: &Root,
    workflow_id: &str,
) -> Result<HistoryBinding, HistoryError> {
    super::validate_workflow_id(workflow_id).map_err(|_| HistoryError::Invalid)?;
    private_directory(state)?;
    let ownership = registry_directory.join(workflow_id);
    let owner = ownership.to_str().ok_or(HistoryError::Invalid)?;
    let location = read_location(state, workflow_id, owner)?.ok_or(HistoryError::Invalid)?;
    if !safe_location(
        history_home,
        &ownership,
        &location.relative_history_root,
        workflow_id,
    ) {
        return Err(HistoryError::Invalid);
    }
    let home = Root::open(history_home, true, None)?;
    let mut current = home.open_dir("")?;
    for part in location
        .relative_history_root
        .split('/')
        .chain(std::iter::once(workflow_id))
    {
        current = current.open_dir(part)?;
        let info = current.stat_at("")?.info;
        if info.uid != current_euid() || info.mode & 0o022 != 0 {
            return Err(HistoryError::Invalid);
        }
    }
    if Root::open(history_home, true, None)?.identity() != home.identity() {
        return Err(HistoryError::Invalid);
    }
    let identity = current.identity();
    Ok(HistoryBinding {
        relative_history_root: location.relative_history_root,
        device: identity.dev,
        inode: identity.ino,
    })
}

/// Verify durable before-delete history without requiring the workflow's live pathname.
pub(super) fn verify_before_delete(
    history_home: &Path,
    registry_directory: &Path,
    state: &Root,
    workflow_id: &str,
    canonical_ownership: &Path,
    transaction_id: &str,
    binding: &HistoryBinding,
) -> Result<(), HistoryError> {
    if &selected_binding(history_home, registry_directory, state, workflow_id)? != binding {
        return Err(HistoryError::Invalid);
    }
    let relative = format!("{}/{workflow_id}", binding.relative_history_root);
    let home = Root::open(history_home, true, None)?;
    let history = home.open_dir(&relative)?;
    let identity = history.identity();
    if identity.dev != binding.device || identity.ino != binding.inode {
        return Err(HistoryError::Invalid);
    }
    let target = history_target(
        canonical_ownership.to_str().ok_or(HistoryError::Invalid)?,
        workflow_id,
        &serde_json::Map::new(),
    );
    verify_captured_bundle(
        &history,
        &format!("registry-before-{transaction_id}"),
        &target,
    )?;
    if home.open_dir(&relative)?.identity() != identity {
        return Err(HistoryError::Invalid);
    }
    Ok(())
}

/// Verify the exact replacement snapshot and its objects without modifying history.
pub(super) fn verify_after_snapshot(
    (history_home, registry_directory, registry, state): (&Path, &Path, &Root, &Root),
    workflow_id: &str,
    transaction_id: &str,
    binding: &HistoryBinding,
) -> Result<(), HistoryError> {
    if &selected_binding(history_home, registry_directory, state, workflow_id)? != binding
        || Root::open(registry_directory, true, None)?.identity() != registry.identity()
    {
        return Err(HistoryError::Invalid);
    }
    let live = registry.open_dir(workflow_id)?;
    let ownership = live.stable_path()?;
    if Root::open(&registry_directory.join(workflow_id), true, None)?.identity() != live.identity()
    {
        return Err(HistoryError::Invalid);
    }
    let definition = read_definition(&live)?;
    let target = history_target(
        ownership.to_str().ok_or(HistoryError::Invalid)?,
        workflow_id,
        &definition,
    );
    let expected = inventory(target.clone(), &live)?;
    let store = SnapshotStore::open(
        history_home,
        &history_home
            .join(&binding.relative_history_root)
            .join(workflow_id),
        &ownership,
    )?;
    let (snapshot, _) = store.read_bundle(&format!("registry-after-{transaction_id}"), &target)?;
    if snapshot.bundle_digest != expected.bundle_digest
        || Root::open(registry_directory, true, None)?.identity() != registry.identity()
        || registry.open_dir(workflow_id)?.identity() != live.identity()
        || Root::open(&ownership, true, None)?.identity() != live.identity()
        || &selected_binding(history_home, registry_directory, state, workflow_id)? != binding
    {
        return Err(HistoryError::Invalid);
    }
    Ok(())
}

fn missing(error: &FsafeError) -> bool {
    matches!(error, FsafeError::Io { source, .. } if source.kind() == std::io::ErrorKind::NotFound)
}

fn relative_path(path: &str) -> bool {
    !path.is_empty()
        && !path.contains('\\')
        && path
            .split('/')
            .all(|part| !part.is_empty() && part != "." && part != "..")
        && Path::new(path)
            .components()
            .all(|part| matches!(part, Component::Normal(_)))
}

fn safe_location(home: &Path, ownership: &Path, relative: &str, id: &str) -> bool {
    let valid_absolute = |path: &Path| {
        path.is_absolute()
            && path
                .components()
                .all(|part| matches!(part, Component::RootDir | Component::Normal(_)))
    };
    let path = home.join(relative).join(id);
    valid_absolute(home)
        && valid_absolute(ownership)
        && relative_path(relative)
        && !path.starts_with(ownership)
        && !ownership.starts_with(&path)
}

fn private_directory(root: &Root) -> Result<(), HistoryError> {
    let info = root.stat_at("")?.info;
    if info.uid != current_euid() || info.mode & 0o077 != 0 {
        return Err(HistoryError::Invalid);
    }
    Ok(())
}

fn ensure_history_path(home: &Root, relative: &str, id: &str) -> Result<(), HistoryError> {
    let mut current = home.open_dir("")?;
    for part in relative.split('/').chain(std::iter::once(id)) {
        let next = match current.open_dir(part) {
            Ok(root) => root,
            Err(error) if missing(&error) => {
                current.mkdir_at(part, 0o700)?;
                current.sync_dir(SyncMode::StandardFsync)?;
                current.open_dir(part)?
            }
            Err(error) => return Err(error.into()),
        };
        let info = next.stat_at("")?.info;
        if info.uid != current_euid() || info.mode & 0o022 != 0 {
            return Err(HistoryError::Invalid);
        }
        current = next;
    }
    Ok(())
}

fn read_location(
    state: &Root,
    id: &str,
    ownership: &str,
) -> Result<Option<Location>, HistoryError> {
    let name = format!("history-root-{id}.json");
    let info = match state.stat_at(&name) {
        Ok(info) => info.info,
        Err(error) if missing(&error) => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    if info.kind != FileKind::Regular
        || info.uid != current_euid()
        || info.mode & 0o077 != 0
        || info.nlink != 1
    {
        return Err(HistoryError::Invalid);
    }
    let bytes = state.read_file(&name, 65536)?;
    let value: Location = serde_json::from_slice(&bytes)?;
    if serde_json::to_vec(&value)? != bytes
        || value.schema_version != 1
        || value.workflow_id != id
        || value.ownership_root != ownership
        || !relative_path(&value.relative_history_root)
    {
        return Err(HistoryError::Invalid);
    }
    Ok(Some(value))
}

fn select_location(home: &Root, requested: Option<&str>) -> Result<String, HistoryError> {
    if let Some(value) = requested {
        return Ok(value.to_owned());
    }
    match home.open_dir(".noko/workflow-history") {
        Ok(_) => Ok(".noko/workflow-history".into()),
        Err(error) if missing(&error) => match home.open_dir(".riela/workflow-history") {
            Ok(_) => Ok(".riela/workflow-history".into()),
            Err(error) if missing(&error) => Ok(".noko/workflow-history".into()),
            Err(error) => Err(error.into()),
        },
        Err(error) => Err(error.into()),
    }
}

fn requested_location<'a>(
    definition: &'a serde_json::Map<String, serde_json::Value>,
    home: &Path,
    ownership: &Path,
    workflow_id: &str,
) -> Result<Option<&'a str>, HistoryError> {
    let requested = definition
        .get("loop")
        .and_then(|v| v.get("selfEvolution"))
        .and_then(|v| v.get("historyRoot"))
        .map(|value| value.as_str().ok_or(HistoryError::Invalid))
        .transpose()?;
    if requested.is_some_and(|value| !safe_location(home, ownership, value, workflow_id)) {
        return Err(HistoryError::Invalid);
    }
    Ok(requested)
}

fn history_target(
    canonical_ownership: &str,
    workflow_id: &str,
    definition: &serde_json::Map<String, serde_json::Value>,
) -> BundleIdentity {
    BundleIdentity {
        workflow_id: workflow_id.into(),
        source_scope: HistoryScope::User,
        source_kind: HistorySourceKind::AuthoredWorkflow,
        workflow_directory: canonical_ownership.into(),
        ownership_root: canonical_ownership.into(),
        package_directory: None,
        package_name: None,
        package_version: None,
        workflow_contract_version: definition
            .get("workflowContractVersion")
            .and_then(|v| v.as_str())
            .map(str::to_owned),
        source_mutable: true,
    }
}

fn read_definition(
    root: &Root,
) -> Result<serde_json::Map<String, serde_json::Value>, HistoryError> {
    match serde_json::from_slice(&root.read_file("workflow.json", 16 * 1024 * 1024)?)? {
        serde_json::Value::Object(definition) => Ok(definition),
        _ => Err(HistoryError::Invalid),
    }
}

fn fixed_location(
    history_home: &Path,
    registry_directory: &Path,
    state: &Root,
    workflow_id: &str,
    definition: &serde_json::Map<String, serde_json::Value>,
) -> Result<Option<String>, HistoryError> {
    let ownership = registry_directory.join(workflow_id);
    let owner = ownership.to_str().ok_or(HistoryError::Invalid)?;
    let requested = requested_location(definition, history_home, &ownership, workflow_id)?;
    let fixed = match read_location(state, workflow_id, owner)? {
        Some(existing) => Some(existing.relative_history_root),
        None => requested.map(str::to_owned),
    };
    if fixed
        .as_ref()
        .is_some_and(|relative| !safe_location(history_home, &ownership, relative, workflow_id))
    {
        return Err(HistoryError::Invalid);
    }
    Ok(fixed)
}

pub(super) fn fixed_stage_location(
    history_home: &Path,
    registry_directory: &Path,
    state: &Root,
    workflow_id: &str,
    staged: &Root,
) -> Result<Option<String>, HistoryError> {
    fixed_location(
        history_home,
        registry_directory,
        state,
        workflow_id,
        &read_definition(staged)?,
    )
}

fn stage_location(
    history_home: &Path,
    registry_directory: &Path,
    state: &Root,
    workflow_id: &str,
    definition: &serde_json::Map<String, serde_json::Value>,
) -> Result<(Root, String), HistoryError> {
    let fixed = fixed_location(
        history_home,
        registry_directory,
        state,
        workflow_id,
        definition,
    )?;
    let home = Root::open(history_home, true, None)?;
    let selected = match fixed {
        Some(relative) => relative,
        None => select_location(&home, None)?,
    };
    if !safe_location(
        history_home,
        &registry_directory.join(workflow_id),
        &selected,
        workflow_id,
    ) {
        return Err(HistoryError::Invalid);
    }
    Ok((home, selected))
}

/// An implicit default from a predecessor can only be reselected if its own
/// possible writes cannot move the default between the current and legacy roots.
pub(super) fn predecessor_default_is_proven(
    history_home: &Path,
    destinations: &[(String, Option<String>)],
) -> Result<bool, HistoryError> {
    const CURRENT: &str = ".noko/workflow-history";
    const LEGACY: &str = ".riela/workflow-history";
    let home = Root::open(history_home, true, None)?;
    let optional_directory = |parent: &Root, name| match parent.open_dir(name) {
        Ok(root) => Ok(Some(root)),
        Err(error) if missing(&error) => Ok(None),
        Err(error) => Err(HistoryError::from(error)),
    };
    let legacy = optional_directory(&home, LEGACY)?;
    let current = optional_directory(&home, CURRENT)?;
    let Some(legacy) = legacy else {
        return Ok(true);
    };
    let observed_default = current.as_ref().unwrap_or(&legacy).identity();
    for (workflow, relative) in destinations {
        let Some(relative) = relative else {
            continue;
        };
        let mut prefix = home.open_dir("")?;
        for part in relative
            .split('/')
            .chain(std::iter::once(workflow.as_str()))
        {
            let Some(next) = optional_directory(&prefix, part)? else {
                break;
            };
            if next.identity() == observed_default {
                return Ok(false);
            }
            prefix = next;
        }
    }
    Ok(true)
}

/// Resolve the actual first-writer destination again before the live rename.
pub(super) fn recheck_stage_destination(
    history_home: &Path,
    registry_directory: &Path,
    state: &Root,
    workflow_id: &str,
    staged: &Root,
    check_destination: impl FnOnce(&Path) -> Result<(), HistoryError>,
) -> Result<String, HistoryError> {
    let (home, selected) = stage_location(
        history_home,
        registry_directory,
        state,
        workflow_id,
        &read_definition(staged)?,
    )?;
    check_destination(&home.stable_path()?.join(&selected).join(workflow_id))?;
    Ok(selected)
}

/// Check the eventual history location using the candidate in its detached registry context.
pub(super) fn validate_stage_location(
    history_home: &Path,
    registry_directory: &Path,
    state: &Root,
    workflow_id: &str,
    candidate: &Root,
    require_inventory: bool,
    check_destination: impl FnOnce(&Path) -> Result<(), HistoryError>,
) -> Result<String, HistoryError> {
    let definition = read_definition(candidate)?;
    let (home, selected) = stage_location(
        history_home,
        registry_directory,
        state,
        workflow_id,
        &definition,
    )?;
    check_destination(&home.stable_path()?.join(&selected).join(workflow_id))?;
    let staged_inventory = || {
        let candidate_path = candidate.stable_path()?;
        let candidate_path = candidate_path.to_str().ok_or(SnapshotError::Integrity)?;
        inventory(
            history_target(candidate_path, workflow_id, &definition),
            candidate,
        )
        .map_err(|_| SnapshotError::Integrity)
    };

    let inventory = require_inventory.then(&staged_inventory).transpose()?;
    let mut current = home;
    for part in selected.split('/').chain(std::iter::once(workflow_id)) {
        let next = match current.open_dir(part) {
            Ok(next) => next,
            Err(error) if missing(&error) => {
                verify_storage_parent(&current)?;
                return Ok(selected);
            }
            Err(error) => return Err(error.into()),
        };
        let info = next.stat_at("")?.info;
        if info.uid != current_euid() || info.mode & 0o022 != 0 {
            return Err(HistoryError::Invalid);
        }
        current = next;
    }
    preflight_bundle_storage(&current, || inventory.map_or_else(staged_inventory, Ok))?;
    Ok(selected)
}

fn anchor(state: &Root, location: &Location) -> Result<(), HistoryError> {
    let staging = state.open_dir("record-staging")?;
    private_directory(&staging)?;
    let temp = format!("history-{}.json", uuid::Uuid::new_v4());
    staging.write_atomic(&temp, &serde_json::to_vec(location)?, 0o600)?;
    staging.sync_dir(SyncMode::StandardFsync)?;
    let from = format!("record-staging/{temp}");
    let to = format!("history-root-{}.json", location.workflow_id);
    let result = state.rename_exclusive(&from, &to);
    match result {
        Ok(()) => {
            staging.sync_dir(SyncMode::StandardFsync)?;
            state.sync_dir(SyncMode::StandardFsync)?;
            Ok(())
        }
        Err(FsafeError::AlreadyExists) => {
            staging.unlink_at(&temp)?;
            staging.sync_dir(SyncMode::StandardFsync)?;
            Ok(())
        }
        Err(error) => {
            let _ = staging.unlink_at(&temp);
            Err(error.into())
        }
    }
}

/// Capture an observed live revision. The caller holds catalog and origin locks.
/// Retry verifies the existing snapshot rather than replacing it.
pub(super) fn capture(
    (history_home, clock): (&Path, &dyn noko_clock::Clock),
    registry_directory: &Path,
    registry: &Root,
    state: &Root,
    workflow_id: &str,
    transaction_id: &str,
    before: bool,
) -> Result<(), HistoryError> {
    capture_checked(
        (history_home, clock),
        (registry_directory, registry, state),
        workflow_id,
        transaction_id,
        (before, None),
        |_, _| Ok(()),
    )
}

pub(super) fn capture_checked(
    (history_home, clock): (&Path, &dyn noko_clock::Clock),
    (registry_directory, registry, state): (&Path, &Root, &Root),
    workflow_id: &str,
    transaction_id: &str,
    (before, preferred_location): (bool, Option<&str>),
    check_destination: impl Fn(&Path, &str) -> Result<(), HistoryError>,
) -> Result<(), HistoryError> {
    super::validate_workflow_id(workflow_id).map_err(|_| HistoryError::Invalid)?;
    if uuid::Uuid::parse_str(transaction_id)
        .ok()
        .map(|v| v.to_string())
        .as_deref()
        != Some(transaction_id)
        || Root::open(registry_directory, true, None)?.identity() != registry.identity()
    {
        return Err(HistoryError::Invalid);
    }
    private_directory(state)?;
    let ownership = registry_directory.join(workflow_id);
    let ownership_text = ownership.to_str().ok_or(HistoryError::Invalid)?;
    let live = registry.open_dir(workflow_id)?;
    let definition = read_definition(&live)?;
    let requested = requested_location(&definition, history_home, &ownership, workflow_id)?;
    let home = Root::open(history_home, true, None)?;
    let selected = if let Some(existing) = read_location(state, workflow_id, ownership_text)? {
        existing.relative_history_root
    } else {
        let relative = if let Some(preferred) = preferred_location {
            if requested.is_some_and(|value| value != preferred) {
                return Err(HistoryError::Invalid);
            }
            preferred.to_owned()
        } else {
            select_location(&home, requested)?
        };
        if !safe_location(history_home, &ownership, &relative, workflow_id) {
            return Err(HistoryError::Invalid);
        }
        check_destination(
            &home.stable_path()?.join(&relative).join(workflow_id),
            &relative,
        )?;
        ensure_history_path(&home, &relative, workflow_id)?;
        anchor(
            state,
            &Location {
                schema_version: 1,
                workflow_id: workflow_id.into(),
                ownership_root: ownership_text.into(),
                relative_history_root: relative,
            },
        )?;
        read_location(state, workflow_id, ownership_text)?
            .ok_or(HistoryError::Invalid)?
            .relative_history_root
    };
    if !safe_location(history_home, &ownership, &selected, workflow_id) {
        return Err(HistoryError::Invalid);
    }
    check_destination(
        &home.stable_path()?.join(&selected).join(workflow_id),
        &selected,
    )?;
    ensure_history_path(&home, &selected, workflow_id)?;
    let history_binding = selected_binding(history_home, registry_directory, state, workflow_id)?;
    if Root::open(&ownership, true, None)?.identity() != live.identity() {
        return Err(HistoryError::Invalid);
    }
    let canonical_ownership = live.stable_path()?;
    let canonical_text = canonical_ownership.to_str().ok_or(HistoryError::Invalid)?;
    let target = history_target(canonical_text, workflow_id, &definition);
    let captured = inventory(target.clone(), &live)?;
    let store = SnapshotStore::open(
        history_home,
        &history_home.join(&selected).join(workflow_id),
        &canonical_ownership,
    )?;
    let id = format!(
        "registry-{}-{transaction_id}",
        if before { "before" } else { "after" }
    );
    match store.read_bundle(&id, &target) {
        Ok((manifest, _)) if manifest.bundle_digest == captured.bundle_digest => Ok(()),
        Ok(_) => Err(HistoryError::Invalid),
        Err(SnapshotError::Filesystem(error)) if missing(&error) => {
            match store.publish_bundle(&id, &captured, clock.now()) {
                Ok(_) => Ok(()),
                Err(SnapshotError::Filesystem(FsafeError::AlreadyExists)) => {
                    let (manifest, _) = store.read_bundle(&id, &target)?;
                    if manifest.bundle_digest == captured.bundle_digest {
                        Ok(())
                    } else {
                        Err(HistoryError::Invalid)
                    }
                }
                Err(error) => Err(error.into()),
            }
        }
        Err(error) => Err(error.into()),
    }?;
    if Root::open(registry_directory, true, None)?.identity() != registry.identity()
        || registry.open_dir(workflow_id)?.identity() != live.identity()
        || Root::open(&ownership, true, None)?.identity() != live.identity()
        || selected_binding(history_home, registry_directory, state, workflow_id)?
            != history_binding
    {
        return Err(HistoryError::Invalid);
    }
    Ok(())
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::{
        fs,
        os::unix::fs::{PermissionsExt, symlink},
    };

    #[test]
    fn first_writer_history_captures_and_verifies_retries() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let home = base.join("history-home");
        let registry_path = base.join("registry");
        let state_path = registry_path.join(".registry-state");
        fs::create_dir(&home).unwrap();
        fs::create_dir_all(state_path.join("record-staging")).unwrap();
        fs::set_permissions(&state_path, fs::Permissions::from_mode(0o700)).unwrap();
        fs::set_permissions(
            state_path.join("record-staging"),
            fs::Permissions::from_mode(0o700),
        )
        .unwrap();
        fs::create_dir(registry_path.join("sample")).unwrap();
        let workflow = registry_path.join("sample/workflow.json");
        let first = r#"{"id":"sample","loop":{"selfEvolution":{"historyRoot":"history-a"}}}"#;
        let second = r#"{"id":"sample","loop":{"selfEvolution":{"historyRoot":"history-b"}}}"#;
        fs::write(&workflow, first).unwrap();
        let registry = Root::open(&registry_path, true, None).unwrap();
        let state = registry.open_dir(".registry-state").unwrap();
        let id = uuid::Uuid::new_v4().to_string();
        capture(
            (&home, &noko_clock::SystemClock),
            &registry_path,
            &registry,
            &state,
            "sample",
            &id,
            true,
        )
        .unwrap();
        capture(
            (&home, &noko_clock::SystemClock),
            &registry_path,
            &registry,
            &state,
            "sample",
            &id,
            true,
        )
        .unwrap();
        fs::write(&workflow, second).unwrap();
        assert!(
            capture(
                (&home, &noko_clock::SystemClock),
                &registry_path,
                &registry,
                &state,
                "sample",
                &id,
                true
            )
            .is_err()
        );
        capture(
            (&home, &noko_clock::SystemClock),
            &registry_path,
            &registry,
            &state,
            "sample",
            &id,
            false,
        )
        .unwrap();
        assert!(!home.join("history-b").exists());
        let identity = BundleIdentity {
            workflow_id: "sample".into(),
            source_scope: HistoryScope::User,
            source_kind: HistorySourceKind::AuthoredWorkflow,
            workflow_directory: registry_path.join("sample").to_str().unwrap().into(),
            ownership_root: registry_path.join("sample").to_str().unwrap().into(),
            package_directory: None,
            package_name: None,
            package_version: None,
            workflow_contract_version: None,
            source_mutable: true,
        };
        let store = SnapshotStore::open(
            &home,
            &home.join("history-a/sample"),
            &registry_path.join("sample"),
        )
        .unwrap();
        for (which, expected) in [("before", first), ("after", second)] {
            let (_, files) = store
                .read_bundle(&format!("registry-{which}-{id}"), &identity)
                .unwrap();
            assert_eq!(
                files
                    .iter()
                    .find(|file| file.metadata.relative_path == "workflow.json")
                    .unwrap()
                    .bytes,
                expected.as_bytes()
            );
        }
        let binding = selected_binding(&home, &registry_path, &state, "sample").unwrap();
        fs::rename(
            home.join("history-a/sample"),
            home.join("history-a/displaced"),
        )
        .unwrap();
        fs::create_dir(home.join("history-a/sample")).unwrap();
        assert_ne!(
            binding,
            selected_binding(&home, &registry_path, &state, "sample").unwrap()
        );
    }

    #[test]
    fn history_rejects_escape_and_symlink_without_writing_outside_home() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let home = base.join("history-home");
        let registry_path = base.join("registry");
        let state_path = registry_path.join(".registry-state");
        let outside = base.join("outside");
        fs::create_dir(&home).unwrap();
        fs::create_dir(&outside).unwrap();
        symlink(&outside, home.join("link")).unwrap();
        fs::create_dir_all(state_path.join("record-staging")).unwrap();
        fs::set_permissions(&state_path, fs::Permissions::from_mode(0o700)).unwrap();
        fs::set_permissions(
            state_path.join("record-staging"),
            fs::Permissions::from_mode(0o700),
        )
        .unwrap();
        fs::create_dir(registry_path.join("sample")).unwrap();
        let workflow = registry_path.join("sample/workflow.json");
        let registry = Root::open(&registry_path, true, None).unwrap();
        let state = registry.open_dir(".registry-state").unwrap();
        let id = uuid::Uuid::new_v4().to_string();
        for path in ["../outside", "link"] {
            fs::write(
                &workflow,
                format!(
                    r#"{{"id":"sample","loop":{{"selfEvolution":{{"historyRoot":"{path}"}}}}}}"#
                ),
            )
            .unwrap();
            assert!(
                capture(
                    (&home, &noko_clock::SystemClock),
                    &registry_path,
                    &registry,
                    &state,
                    "sample",
                    &id,
                    true
                )
                .is_err()
            );
        }
        assert_eq!(fs::read_dir(outside).unwrap().count(), 0);
        assert!(!state_path.join("history-root-sample.json").exists());
    }
}
