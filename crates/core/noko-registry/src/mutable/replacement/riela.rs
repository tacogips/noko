//! Validation of Riela's legacy mutable-registry journal format.
use super::MutableError;
use serde::Deserialize;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Journal {
    schema_version: u32,
    workflow_id: String,
    transaction_id: String,
    phase: Phase,
    had_original: bool,
    replacement_digest: String,
    destination_path: String,
    staging_path: String,
    backup_path: Option<String>,
    operation: Option<String>,
}

#[derive(Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
enum Phase {
    Prepared,
    MovingOriginal,
    OriginalBackedUp,
    PublishingReplacement,
    ReplacementPublished,
}

pub(super) fn validate(name: &str, raw: &[u8]) -> Result<(), MutableError> {
    let journal: Journal =
        serde_json::from_slice(raw).map_err(|_| MutableError::RecoveryRequired)?;
    let canonical_id = uuid::Uuid::parse_str(&journal.transaction_id)
        .ok()
        .is_some_and(|id| id.to_string() == journal.transaction_id);
    let digest_valid = journal.replacement_digest.len() == 64
        && journal
            .replacement_digest
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b));
    let backup = journal.had_original.then(|| {
        format!(
            ".registry-state/backups/{}/{}",
            journal.workflow_id, journal.transaction_id
        )
    });
    if journal.schema_version != 1
        || super::super::validate_workflow_id(&journal.workflow_id).is_err()
        || !canonical_id
        || !digest_valid
        || journal
            .operation
            .as_deref()
            .is_some_and(|op| op != "replace")
        || name != format!("{}.json", journal.workflow_id)
        || journal.destination_path != journal.workflow_id
        || journal.staging_path != format!(".registry-state/staging/{}", journal.transaction_id)
        || journal.backup_path != backup
    {
        return Err(MutableError::RecoveryRequired);
    }
    Ok(())
}

/// Recover a Riela replacement while the catalog lock is held.
pub(super) fn recover(
    registry: &noko_fsafe::Root,
    state: &noko_fsafe::Root,
    owner: &super::MutableRegistry,
    name: &str,
    raw: &[u8],
) -> Result<(), MutableError> {
    validate(name, raw)?;
    let journal: Journal = serde_json::from_slice(raw)?;
    if !journal.had_original {
        return Err(MutableError::RecoveryRequired);
    }
    let parent_path = owner
        .directory
        .parent()
        .ok_or(MutableError::RecoveryRequired)?;
    let registry_name = owner
        .directory
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or(MutableError::RecoveryRequired)?;
    let parent = noko_fsafe::Root::open(parent_path, true, None)?;
    if parent.open_dir(registry_name)?.identity() != registry.identity() {
        return Err(MutableError::RecoveryRequired);
    }
    let quarantine = format!(".noko-registry-quarantine-{}", journal.transaction_id);
    let quarantine_path = parent_path.join(&quarantine);
    if super::exists(&parent, &quarantine)? {
        return Err(MutableError::RielaBackupQuarantined(quarantine_path));
    }
    let staging = state.open_dir("staging")?;
    let backups = state.open_dir("backups")?;
    let destination = super::exists(registry, &journal.workflow_id)?;
    let staged = super::exists(&staging, &journal.transaction_id)?;
    let backup_dir = if super::exists(&backups, &journal.workflow_id)? {
        Some(backups.open_dir(&journal.workflow_id)?)
    } else {
        None
    };
    let backup = match &backup_dir {
        Some(dir) => super::exists(dir, &journal.transaction_id)?,
        None => false,
    };
    let published = destination
        && riela_digest(&registry.open_dir(&journal.workflow_id)?)? == journal.replacement_digest;
    if staged {
        let staged = staging.open_dir(&journal.transaction_id)?;
        if riela_digest(&staged)? != journal.replacement_digest {
            return Err(MutableError::RecoveryRequired);
        }
    }
    if published {
        if staged {
            return Err(MutableError::RecoveryRequired);
        }
        if backup {
            // Riela's journal does not authenticate the original tree. Keep it
            // intact and retain the journal so every subsequent open reports it.
            parent.rename_exclusive(
                &format!(
                    "{registry_name}/.registry-state/backups/{}/{}",
                    journal.workflow_id, journal.transaction_id
                ),
                &quarantine,
            )?;
            backup_dir
                .as_ref()
                .ok_or(MutableError::RecoveryRequired)?
                .sync_dir(noko_fsafe::SyncMode::StandardFsync)?;
            parent.sync_dir(noko_fsafe::SyncMode::StandardFsync)?;
            return Err(MutableError::RielaBackupQuarantined(quarantine_path));
        }
    } else if backup {
        if destination || !staged {
            return Err(MutableError::RecoveryRequired);
        }
        // Persist an upstream-recognized rollback phase before the rename, so
        // another recovery can resume if the process stops after the rename.
        let mut record: serde_json::Value = serde_json::from_slice(raw)?;
        record["phase"] = "movingOriginal".into();
        state
            .open_dir("transactions")?
            .write_atomic(name, &serde_json::to_vec(&record)?, 0o600)?;
        registry.rename_exclusive(
            &format!(
                ".registry-state/backups/{}/{}",
                journal.workflow_id, journal.transaction_id
            ),
            &journal.workflow_id,
        )?;
        registry.sync_dir(noko_fsafe::SyncMode::StandardFsync)?;
        backup_dir
            .as_ref()
            .ok_or(MutableError::RecoveryRequired)?
            .sync_dir(noko_fsafe::SyncMode::StandardFsync)?;
    } else if !destination || !matches!(journal.phase, Phase::Prepared | Phase::MovingOriginal) {
        return Err(MutableError::RecoveryRequired);
    }
    if staged {
        staging.remove_sealed_tree(&journal.transaction_id)?;
        staging.sync_dir(noko_fsafe::SyncMode::StandardFsync)?;
    }
    let transactions = state.open_dir("transactions")?;
    transactions.unlink_at(name)?;
    transactions.sync_dir(noko_fsafe::SyncMode::StandardFsync)?;
    Ok(())
}

fn riela_digest(root: &noko_fsafe::Root) -> Result<String, MutableError> {
    const MAX_FILE_BYTES: u64 = 16 * 1024 * 1024;
    let mut records = Vec::new();
    for entry in root.inventory()? {
        let line = match entry.info.kind {
            noko_fsafe::FileKind::Directory => format!("directory\t{}", entry.path),
            noko_fsafe::FileKind::Regular => format!(
                "file\t{}\t{}",
                entry.path,
                super::hex(&root.read_file(&entry.path, MAX_FILE_BYTES)?)
            ),
            _ => return Err(MutableError::RecoveryRequired),
        };
        records.push(line);
    }
    records.sort();
    Ok(super::hex(records.join("\n").as_bytes()))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn copy_tree(source: &std::path::Path, destination: &std::path::Path) {
        std::fs::create_dir_all(destination).unwrap();
        for entry in std::fs::read_dir(source).unwrap() {
            let entry = entry.unwrap();
            let target = destination.join(entry.file_name());
            if entry.file_type().unwrap().is_dir() {
                copy_tree(&entry.path(), &target);
            } else {
                std::fs::copy(entry.path(), target).unwrap();
            }
        }
    }

    /// Copies a captured registry and recreates the empty `.registry-state`
    /// directories that git cannot store in the committed fixture.
    fn copy_capture(source: &std::path::Path, destination: &std::path::Path) {
        copy_tree(source, destination);
        for dir in ["locks", "transactions", "staging", "backups"] {
            std::fs::create_dir_all(destination.join(".registry-state").join(dir)).unwrap();
        }
    }

    #[test]
    fn recovers_captured_phases_and_preserves_unauthenticated_published_backup() {
        let captures = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../testdata/golden/interop/c-registry");
        for phase in [
            "prepared",
            "movingOriginal",
            "originalBackedUp",
            "publishingReplacement",
            "replacementPublished",
        ] {
            let temp = tempfile::tempdir().unwrap();
            let path = temp.path().canonicalize().unwrap().join("registry");
            copy_capture(&captures.join(phase).join("interrupted"), &path);
            let owner = super::super::MutableRegistry::new(path.clone(), temp.path().to_owned());
            let registry = noko_fsafe::Root::open(&path, true, None).unwrap();
            let state = registry.open_dir(".registry-state").unwrap();
            let raw =
                std::fs::read(path.join(".registry-state/transactions/capture-registry.json"))
                    .unwrap();
            let journal: Journal = serde_json::from_slice(&raw).unwrap();
            let result = recover(&registry, &state, &owner, "capture-registry.json", &raw);
            if phase == "replacementPublished" {
                let quarantine = match result {
                    Err(MutableError::RielaBackupQuarantined(path)) => path,
                    other => panic!("{phase}: {other:?}"),
                };
                assert!(quarantine.join("workflow.json").is_file());
                assert!(
                    matches!(recover(&registry, &state, &owner, "capture-registry.json", &raw), Err(MutableError::RielaBackupQuarantined(path)) if path == quarantine)
                );
                assert!(
                    !path
                        .join(format!(
                            ".registry-state/backups/capture-registry/{}",
                            journal.transaction_id
                        ))
                        .exists()
                );
            } else {
                result.unwrap_or_else(|err| panic!("{phase}: {err}"));
                assert!(
                    !path
                        .join(".registry-state/transactions/capture-registry.json")
                        .exists()
                );
            }
            assert_eq!(
                std::fs::read(path.join("capture-registry/workflow.json")).unwrap(),
                std::fs::read(
                    captures
                        .join(phase)
                        .join("recovered/capture-registry/workflow.json")
                )
                .unwrap(),
                "{phase}"
            );
        }
    }

    #[test]
    fn validates_all_captured_riela_journals_and_rejects_path_tampering() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../testdata/golden/interop/c-registry");
        for phase in [
            "prepared",
            "movingOriginal",
            "originalBackedUp",
            "publishingReplacement",
            "replacementPublished",
        ] {
            let raw = std::fs::read(
                root.join(phase)
                    .join("interrupted/.registry-state/transactions/capture-registry.json"),
            )
            .unwrap();
            assert!(validate("capture-registry.json", &raw).is_ok(), "{phase}");
            let mut json: serde_json::Value = serde_json::from_slice(&raw).unwrap();
            json["stagingPath"] = "../../outside".into();
            assert!(
                validate("capture-registry.json", &serde_json::to_vec(&json).unwrap()).is_err()
            );
        }
    }

    #[test]
    fn multiple_riela_journals_fail_closed_without_modification() {
        use std::os::unix::fs::PermissionsExt;

        let capture = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../testdata/golden/interop/c-registry/prepared/interrupted");
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().canonicalize().unwrap().join("registry");
        copy_capture(&capture, &path);
        let state_path = path.join(".registry-state");
        for dir in ["transactions", "staging", "backups"] {
            std::fs::set_permissions(state_path.join(dir), std::fs::Permissions::from_mode(0o700))
                .unwrap();
        }
        let transactions = state_path.join("transactions");
        let first_path = transactions.join("capture-registry.json");
        let first = std::fs::read(&first_path).unwrap();
        let mut second: serde_json::Value = serde_json::from_slice(&first).unwrap();
        second["workflowId"] = "other-registry".into();
        second["destinationPath"] = "other-registry".into();
        let transaction_id = second["transactionId"].as_str().unwrap();
        second["backupPath"] =
            format!(".registry-state/backups/other-registry/{transaction_id}").into();
        let second = serde_json::to_vec(&second).unwrap();
        let second_path = transactions.join("other-registry.json");
        std::fs::write(&second_path, &second).unwrap();
        std::fs::set_permissions(&second_path, std::fs::Permissions::from_mode(0o600)).unwrap();
        assert!(validate("capture-registry.json", &first).is_ok());
        assert!(validate("other-registry.json", &second).is_ok());

        let owner = super::super::MutableRegistry::new(path.clone(), temp.path().to_owned());
        let registry = noko_fsafe::Root::open(&path, true, None).unwrap();
        let state = registry.open_dir(".registry-state").unwrap();
        assert!(matches!(
            super::super::recovery::recover_all(&registry, &state, &owner),
            Err(MutableError::RecoveryRequired)
        ));
        assert_eq!(std::fs::read(first_path).unwrap(), first);
        assert_eq!(std::fs::read(second_path).unwrap(), second);
    }
}
