#![cfg(unix)]

use noko_flock::LockRegistry;
use noko_registry::{
    activation::{ActivationRecord, ActivationStore, OriginId},
    mutable::{MutableDeletePhase, MutableError, MutableRegistry, MutableReplacePhase},
    reglock::Held,
};
use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    path::{Path, PathBuf},
};

struct Fixture {
    _temp: tempfile::TempDir,
    base: PathBuf,
    registry: PathBuf,
    candidate: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let registry = base.join("temporary-workflows");
        let candidate = base.join("candidate");
        for dir in [
            registry.join(".registry-state/locks"),
            registry.join(".registry-state/transactions"),
            registry.join("sample"),
            candidate.clone(),
            base.join("history-home"),
            base.join("workflow-state"),
        ] {
            fs::create_dir_all(&dir).unwrap();
            fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
        }
        fs::set_permissions(
            registry.join(".registry-state"),
            fs::Permissions::from_mode(0o700),
        )
        .unwrap();
        fs::write(registry.join("sample/workflow.json"), workflow("old")).unwrap();
        fs::write(registry.join("sample/extra"), b"old descendant").unwrap();
        fs::write(candidate.join("workflow.json"), workflow("new")).unwrap();
        fs::write(candidate.join("extra"), b"new descendant").unwrap();
        Self {
            _temp: temp,
            base,
            registry,
            candidate,
        }
    }

    fn store(&self) -> MutableRegistry {
        MutableRegistry::with_history_home(
            self.registry.clone(),
            self.base.clone(),
            self.base.join("history-home"),
        )
    }

    fn state(&self) -> PathBuf {
        self.registry.join(".registry-state")
    }

    fn retirement(&self) -> PathBuf {
        fs::read_dir(self.state().join("retirement"))
            .unwrap()
            .next()
            .unwrap()
            .unwrap()
            .path()
    }

    fn pending_count(&self) -> usize {
        fs::read_dir(self.state().join("transactions"))
            .unwrap()
            .count()
    }
}

fn workflow(label: &str) -> String {
    format!(r#"{{"id":"sample","nodes":[{{"id":"{label}","kind":"agent"}}]}}"#)
}

fn activation(fixture: &Fixture, value: Option<ActivationRecord>) -> (OriginId, ActivationStore) {
    let origin = OriginId(fixture.store().open("sample", &|_| true).unwrap().origin_id);
    let store = ActivationStore::new(fixture.base.join("workflow-state"));
    let mut held = Held::new();
    held.acquire_activation(&LockRegistry::new(), &store.lock_path())
        .unwrap();
    store.set(&held, origin.clone(), value).unwrap();
    (origin, store)
}

fn activation_record(store: &ActivationStore, origin: &OriginId) -> Option<ActivationRecord> {
    let mut held = Held::new();
    held.acquire_activation(&LockRegistry::new(), &store.lock_path())
        .unwrap();
    store.record(&held, origin).unwrap()
}

fn snapshot(root: &Path) -> Vec<(PathBuf, u32, Option<Vec<u8>>)> {
    fn walk(root: &Path, dir: &Path, result: &mut Vec<(PathBuf, u32, Option<Vec<u8>>)>) {
        let mut entries: Vec<_> = fs::read_dir(dir)
            .unwrap()
            .map(|e| e.unwrap().path())
            .collect();
        entries.sort();
        for path in entries {
            let metadata = fs::symlink_metadata(&path).unwrap();
            let bytes = if metadata.is_file() {
                Some(fs::read(&path).unwrap())
            } else if metadata.is_symlink() {
                Some(
                    fs::read_link(&path)
                        .unwrap()
                        .as_os_str()
                        .as_encoded_bytes()
                        .to_vec(),
                )
            } else {
                None
            };
            result.push((
                path.strip_prefix(root).unwrap().to_owned(),
                metadata.permissions().mode(),
                bytes,
            ));
            if metadata.is_dir() {
                walk(root, &path, result);
            }
        }
    }
    let mut result = Vec::new();
    walk(root, root, &mut result);
    result
}

#[test]
fn replacement_reopens_across_retirement_boundaries_and_partial_removal() {
    for (phase, remove_child) in [
        (MutableReplacePhase::RetirementPrepared, false),
        (MutableReplacePhase::RetirementRenamed, false),
        (MutableReplacePhase::RetirementRenamed, true),
        (MutableReplacePhase::RetirementRemoved, false),
    ] {
        let fixture = Fixture::new();
        assert!(
            fixture
                .store()
                .replace_with_hook(
                    "sample",
                    &fixture.candidate,
                    &|_| true,
                    &|current| if current == phase {
                        Err(MutableError::Invalid)
                    } else {
                        Ok(())
                    }
                )
                .is_err()
        );
        assert_eq!(fixture.pending_count(), 1);
        if remove_child {
            fs::remove_file(fixture.retirement().join("extra")).unwrap();
        }
        fixture.store().open("sample", &|_| true).unwrap();
        assert_eq!(
            fs::read(fixture.registry.join("sample/workflow.json")).unwrap(),
            workflow("new").as_bytes()
        );
        assert_eq!(fixture.pending_count(), 0);
        assert_eq!(
            fs::read_dir(fixture.state().join("retirement"))
                .unwrap()
                .count(),
            0
        );
    }
}

#[test]
fn deletion_reopens_across_retirement_boundaries_and_partial_removal() {
    for (phase, remove_child) in [
        (MutableDeletePhase::RetirementPrepared, false),
        (MutableDeletePhase::RetirementRenamed, false),
        (MutableDeletePhase::RetirementRenamed, true),
        (MutableDeletePhase::RetirementRemoved, false),
    ] {
        let fixture = Fixture::new();
        let (origin, activation) = activation(
            &fixture,
            Some(ActivationRecord {
                reason: "paused".into(),
            }),
        );
        assert!(
            fixture
                .store()
                .delete_with_hook("sample", &|current| if current == phase {
                    Err(MutableError::Invalid)
                } else {
                    Ok(())
                })
                .is_err()
        );
        assert_eq!(fixture.pending_count(), 1);
        if remove_child {
            fs::remove_file(fixture.retirement().join("extra")).unwrap();
        }
        assert!(fixture.store().open("sample", &|_| true).is_err());
        assert!(!fixture.registry.join("sample").exists());
        assert_eq!(activation_record(&activation, &origin), None);
        assert_eq!(fixture.pending_count(), 0);
        assert_eq!(
            fs::read_dir(fixture.state().join("retirement"))
                .unwrap()
                .count(),
            0
        );
    }
}

#[test]
fn retirement_rejects_wrong_identity_and_symlink_without_changes() {
    for replace_with_symlink in [false, true] {
        let fixture = Fixture::new();
        assert!(
            fixture
                .store()
                .replace_with_hook(
                    "sample",
                    &fixture.candidate,
                    &|_| true,
                    &|current| if current == MutableReplacePhase::RetirementRenamed {
                        Err(MutableError::Invalid)
                    } else {
                        Ok(())
                    }
                )
                .is_err()
        );
        let retired = fixture.retirement();
        let displaced = fixture.base.join("displaced");
        fs::rename(&retired, &displaced).unwrap();
        if replace_with_symlink {
            symlink(&displaced, &retired).unwrap();
        } else {
            fs::create_dir(&retired).unwrap();
            fs::set_permissions(&retired, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let before = snapshot(&fixture.registry);
        let error = fixture.store().open("sample", &|_| true).err();
        if replace_with_symlink {
            assert!(error.is_some(), "symlink must fail closed");
        } else {
            assert!(
                matches!(error, Some(MutableError::RecoveryRequired)),
                "error={error:?}"
            );
        }
        assert_eq!(snapshot(&fixture.registry), before);
        assert_eq!(
            fs::read(displaced.join("extra")).unwrap(),
            b"old descendant"
        );
    }
}

#[test]
fn retirement_rejects_ambiguous_topology_before_recovery() {
    for topology in ["duplicate", "unexpected", "nonprivate"] {
        let fixture = Fixture::new();
        assert!(
            fixture
                .store()
                .replace_with_hook(
                    "sample",
                    &fixture.candidate,
                    &|_| true,
                    &|current| if current == MutableReplacePhase::RetirementRenamed {
                        Err(MutableError::Invalid)
                    } else {
                        Ok(())
                    }
                )
                .is_err()
        );
        let retired = fixture.retirement();
        match topology {
            "duplicate" => {
                let duplicate = fixture
                    .state()
                    .join("backups")
                    .join(retired.file_name().unwrap());
                fs::create_dir(duplicate).unwrap();
            }
            "unexpected" => fs::create_dir(fixture.state().join("retirement/unexpected")).unwrap(),
            "nonprivate" => fs::set_permissions(
                fixture.state().join("retirement"),
                fs::Permissions::from_mode(0o755),
            )
            .unwrap(),
            _ => unreachable!(),
        }
        let before = snapshot(&fixture.registry);
        assert!(
            matches!(
                fixture.store().open("sample", &|_| true),
                Err(MutableError::RecoveryRequired)
            ),
            "{topology}"
        );
        assert_eq!(snapshot(&fixture.registry), before, "{topology}");
    }
}

#[test]
fn rollback_reopens_across_retirement_boundaries_and_partial_removal() {
    use std::{fmt::Write, os::unix::fs::MetadataExt};

    for boundary in ["prepared", "renamed", "partial", "removed"] {
        let fixture = Fixture::new();
        assert!(
            fixture
                .store()
                .replace_with_hook(
                    "sample",
                    &fixture.candidate,
                    &|_| true,
                    &|current| if current == MutableReplacePhase::Prepared {
                        Err(MutableError::Invalid)
                    } else {
                        Ok(())
                    }
                )
                .is_err()
        );
        let state = fixture.state();
        let journal = fs::read_dir(state.join("transactions"))
            .unwrap()
            .next()
            .unwrap()
            .unwrap()
            .path();
        let id = journal.file_stem().unwrap().to_str().unwrap();
        let stage = state.join("staging").join(id);
        let info = fs::metadata(&stage).unwrap();
        let raw = fs::read_to_string(&journal).unwrap();
        let old_record = raw
            .strip_prefix("{\"record\":")
            .unwrap()
            .split(",\"checksum\":")
            .next()
            .unwrap();
        let terminal =
            old_record.replace("\"phase\":\"Prepared\"", "\"phase\":\"CleanupRestored\"");
        assert_ne!(terminal, old_record);
        let record = format!(
            "{},\"retirement\":{{\"path\":\"retirement/{id}\",\"source\":\"staging\",\"dev\":{},\"ino\":{}}}}}",
            terminal.strip_suffix('}').unwrap(),
            info.dev(),
            info.ino()
        );
        let mut checksum = String::new();
        for byte in ring::digest::digest(&ring::digest::SHA256, record.as_bytes()).as_ref() {
            write!(&mut checksum, "{byte:02x}").unwrap();
        }
        fs::write(
            &journal,
            format!("{{\"record\":{record},\"checksum\":\"{checksum}\"}}"),
        )
        .unwrap();
        if boundary != "prepared" {
            let retired = state.join("retirement").join(id);
            fs::rename(&stage, &retired).unwrap();
            if boundary == "partial" {
                fs::remove_file(retired.join("extra")).unwrap();
            }
            if boundary == "removed" {
                fs::remove_dir_all(&retired).unwrap();
            }
        }
        fixture.store().open("sample", &|_| true).unwrap();
        assert_eq!(
            fs::read(fixture.registry.join("sample/workflow.json")).unwrap(),
            workflow("old").as_bytes(),
            "{boundary}"
        );
        assert_eq!(fixture.pending_count(), 0, "{boundary}");
        assert_eq!(
            fs::read_dir(state.join("retirement")).unwrap().count(),
            0,
            "{boundary}"
        );
    }
}
