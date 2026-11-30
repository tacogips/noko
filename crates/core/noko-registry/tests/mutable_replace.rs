#![cfg(unix)]

use noko_registry::mutable::{MutableError, MutableRegistry, MutableReplacePhase};
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

struct Fixture {
    _temp: tempfile::TempDir,
    base: PathBuf,
    registry: PathBuf,
    source: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        fs::create_dir(base.join("history-home")).unwrap();
        let registry = base.join("registry");
        let state = registry.join(".registry-state");
        fs::create_dir_all(state.join("locks")).unwrap();
        fs::create_dir_all(state.join("transactions")).unwrap();
        fs::set_permissions(&state, fs::Permissions::from_mode(0o700)).unwrap();
        fs::set_permissions(
            state.join("transactions"),
            fs::Permissions::from_mode(0o700),
        )
        .unwrap();
        let source = base.join("candidate");
        write_workflow(&registry.join("sample"), "r1");
        write_workflow(&source, "r2");
        fs::write(
            source.join("workflow.json"),
            r#"{"id":"sample","nodes":[{"id":"run","kind":"agent"}]}"#,
        )
        .unwrap();
        Self {
            _temp: temp,
            base,
            registry,
            source,
        }
    }

    fn store(&self) -> MutableRegistry {
        MutableRegistry::with_history_home(
            self.registry.clone(),
            self.base.clone(),
            self.base.join("history-home"),
        )
    }
}

fn write_workflow(path: &Path, revision: &str) {
    fs::create_dir_all(path).unwrap();
    fs::write(path.join("workflow.json"), r#"{"id":"sample","nodes":[{"id":"run","kind":"command","command":{"executable":"run.sh"}}]}"#).unwrap();
    fs::write(path.join("run.sh"), format!("#!/bin/sh\nprintf {revision}")).unwrap();
    fs::set_permissions(path.join("run.sh"), fs::Permissions::from_mode(0o755)).unwrap();
}

fn execution_output(bundle: &noko_registry::mutable::MutableBundle) -> Vec<u8> {
    let node = serde_json::to_value(&bundle.bundle.workflow.nodes[0].kind).unwrap();
    let executable = node["command"]["executable"].as_str().unwrap();
    let output = std::process::Command::new(executable).output().unwrap();
    assert!(output.status.success());
    output.stdout
}

#[test]
fn mutable_replace_public_keeps_pinned_r1_and_rejects_deferred_r1() {
    let fixture = Fixture::new();
    let store = fixture.store();
    let first = store.open("sample", &|_| true).unwrap();
    store.replace("sample", &fixture.source, &|_| true).unwrap();
    let second = store.open("sample", &|_| true).unwrap();
    assert_eq!(execution_output(&first), b"r1");
    assert_eq!(
        second
            .bundle
            .pinned_execution
            .as_ref()
            .unwrap()
            .open_dir("sample")
            .unwrap()
            .read_file("run.sh", 1024)
            .unwrap(),
        b"#!/bin/sh\nprintf r2"
    );
    assert!(matches!(
        store.open_pinned_for_execution(
            &first.origin_id,
            &first.mutable_registry_digest,
            &first.definition_revision,
            &|_| true
        ),
        Err(MutableError::RevisionChangedBeforeLaunch)
    ));
}

#[test]
fn mutable_replace_recovers_both_durable_interruption_boundaries() {
    for (phase, expected) in [
        (MutableReplacePhase::OriginalBackedUp, b"r1".as_slice()),
        (MutableReplacePhase::ReplacementPublished, b"r2".as_slice()),
    ] {
        let fixture = Fixture::new();
        let store = fixture.store();
        assert!(
            store
                .replace_with_hook("sample", &fixture.source, &|_| true, &|current| {
                    if current == phase {
                        Err(MutableError::Invalid)
                    } else {
                        Ok(())
                    }
                })
                .is_err()
        );
        drop(store);
        let reopened = fixture.store();
        assert!(
            reopened
                .open("sample", &|_| true)
                .unwrap()
                .bundle
                .pinned_execution
                .as_ref()
                .unwrap()
                .open_dir("sample")
                .unwrap()
                .read_file("run.sh", 1024)
                .unwrap()
                .ends_with(expected)
        );
        assert!(
            reopened
                .open("sample", &|_| true)
                .unwrap()
                .bundle
                .pinned_execution
                .as_ref()
                .unwrap()
                .open_dir("sample")
                .unwrap()
                .read_file("run.sh", 1024)
                .unwrap()
                .ends_with(expected)
        );
    }
}

fn contents(root: &Path) -> Vec<(PathBuf, u32, Option<Vec<u8>>)> {
    fn visit(base: &Path, path: &Path, out: &mut Vec<(PathBuf, u32, Option<Vec<u8>>)>) {
        let mut entries: Vec<_> = fs::read_dir(path)
            .unwrap()
            .map(|e| e.unwrap().path())
            .collect();
        entries.sort();
        for entry in entries {
            let metadata = fs::symlink_metadata(&entry).unwrap();
            let bytes = if metadata.is_file() {
                Some(fs::read(&entry).unwrap())
            } else {
                None
            };
            out.push((
                entry.strip_prefix(base).unwrap().to_owned(),
                metadata.permissions().mode(),
                bytes,
            ));
            if metadata.is_dir() {
                visit(base, &entry, out);
            }
        }
    }
    let mut out = Vec::new();
    visit(root, root, &mut out);
    out
}

#[test]
fn mutable_replace_recovery_preserves_tampered_backup() {
    let fixture = Fixture::new();
    let store = fixture.store();
    assert!(
        store
            .replace_with_hook("sample", &fixture.source, &|_| true, &|phase| {
                if phase == MutableReplacePhase::OriginalBackedUp {
                    Err(MutableError::Invalid)
                } else {
                    Ok(())
                }
            })
            .is_err()
    );
    let backup = fs::read_dir(fixture.registry.join(".registry-state/backups"))
        .unwrap()
        .next()
        .unwrap()
        .unwrap()
        .path();
    fs::write(backup.join("run.sh"), "tampered").unwrap();
    let before = contents(&fixture.registry);
    assert!(fixture.store().open("sample", &|_| true).is_err());
    assert_eq!(contents(&fixture.registry), before);
}

#[test]
fn mutable_replace_rejects_invalid_candidate_without_changing_live_workflow() {
    let fixture = Fixture::new();
    fs::write(fixture.source.join("workflow.json"), r#"{"id":"other"}"#).unwrap();
    assert!(
        fixture
            .store()
            .replace("sample", &fixture.source, &|_| true)
            .is_err()
    );
    assert_eq!(
        execution_output(&fixture.store().open("sample", &|_| true).unwrap()),
        b"r1"
    );
}

#[test]
fn mutable_replace_recovery_preserves_unreachable_phase_topology() {
    let fixture = Fixture::new();
    let store = fixture.store();
    assert!(
        store
            .replace_with_hook("sample", &fixture.source, &|_| true, &|phase| {
                if phase == MutableReplacePhase::Prepared {
                    Err(MutableError::Invalid)
                } else {
                    Ok(())
                }
            })
            .is_err()
    );
    let state = fixture.registry.join(".registry-state");
    let stage = fs::read_dir(state.join("staging"))
        .unwrap()
        .next()
        .unwrap()
        .unwrap()
        .path();
    let id = stage.file_name().unwrap();
    fs::rename(
        fixture.registry.join("sample"),
        state.join("backups").join(id),
    )
    .unwrap();
    let before = contents(&fixture.registry);
    assert!(fixture.store().open("sample", &|_| true).is_err());
    assert_eq!(contents(&fixture.registry), before);
}

#[test]
fn mutable_replace_recovery_preserves_permission_tampering() {
    for (phase, location, file) in [
        (MutableReplacePhase::OriginalBackedUp, "backups", false),
        (MutableReplacePhase::OriginalBackedUp, "backups", true),
        (MutableReplacePhase::OriginalBackedUp, "staging", false),
        (MutableReplacePhase::OriginalBackedUp, "staging", true),
        (MutableReplacePhase::ReplacementPublished, "live", false),
        (MutableReplacePhase::ReplacementPublished, "live", true),
    ] {
        let fixture = Fixture::new();
        assert!(
            fixture
                .store()
                .replace_with_hook("sample", &fixture.source, &|_| true, &|current| {
                    if current == phase {
                        Err(MutableError::Invalid)
                    } else {
                        Ok(())
                    }
                })
                .is_err()
        );
        let tree = if location == "live" {
            fixture.registry.join("sample")
        } else {
            fs::read_dir(fixture.registry.join(".registry-state").join(location))
                .unwrap()
                .next()
                .unwrap()
                .unwrap()
                .path()
        };
        let target = if file { tree.join("run.sh") } else { tree };
        let mode = fs::metadata(&target).unwrap().permissions().mode();
        fs::set_permissions(&target, fs::Permissions::from_mode(mode ^ 0o020)).unwrap();
        let before = contents(&fixture.registry);
        assert!(
            fixture.store().open("sample", &|_| true).is_err(),
            "{phase:?} {location} {file}"
        );
        assert_eq!(contents(&fixture.registry), before);
    }
}

#[test]
fn mutable_replace_recovery_restarts_during_backup_restore() {
    use std::fmt::Write;

    for restored in [false, true] {
        let fixture = Fixture::new();
        assert!(
            fixture
                .store()
                .replace_with_hook("sample", &fixture.source, &|_| true, &|phase| {
                    if phase == MutableReplacePhase::OriginalBackedUp {
                        Err(MutableError::Invalid)
                    } else {
                        Ok(())
                    }
                })
                .is_err()
        );
        let state = fixture.registry.join(".registry-state");
        let journal = fs::read_dir(state.join("transactions"))
            .unwrap()
            .next()
            .unwrap()
            .unwrap()
            .path();
        let raw = fs::read_to_string(&journal).unwrap();
        let record = raw
            .strip_prefix("{\"record\":")
            .unwrap()
            .split(",\"checksum\":")
            .next()
            .unwrap()
            .replace(
                "\"phase\":\"OriginalBackedUp\"",
                "\"phase\":\"MovingOriginal\"",
            );
        assert!(record.contains("\"phase\":\"MovingOriginal\""));
        let mut checksum = String::new();
        for byte in ring::digest::digest(&ring::digest::SHA256, record.as_bytes()).as_ref() {
            write!(&mut checksum, "{byte:02x}").unwrap();
        }
        fs::write(
            &journal,
            format!("{{\"record\":{record},\"checksum\":\"{checksum}\"}}"),
        )
        .unwrap();
        if restored {
            let backup = fs::read_dir(state.join("backups"))
                .unwrap()
                .next()
                .unwrap()
                .unwrap()
                .path();
            fs::rename(backup, fixture.registry.join("sample")).unwrap();
        }
        for _ in 0..2 {
            let opened = fixture.store().open("sample", &|_| true).unwrap();
            assert_eq!(execution_output(&opened), b"r1");
        }
        assert_eq!(fs::read_dir(state.join("transactions")).unwrap().count(), 0);
    }
}

#[test]
fn mutable_replace_recovery_accepts_legacy_layout() {
    let fixture = Fixture::new();
    assert!(
        fixture
            .store()
            .replace_with_hook("sample", &fixture.source, &|_| true, &|phase| {
                if phase == MutableReplacePhase::OriginalBackedUp {
                    Err(MutableError::Invalid)
                } else {
                    Ok(())
                }
            })
            .is_err()
    );
    let state = fixture.registry.join(".registry-state");
    fs::remove_dir(state.join("record-staging")).unwrap();
    for _ in 0..2 {
        let opened = fixture.store().open("sample", &|_| true).unwrap();
        assert_eq!(execution_output(&opened), b"r1");
    }
    assert_eq!(fs::read_dir(state.join("transactions")).unwrap().count(), 0);
}

#[test]
fn mutable_replace_reopen_rejects_history_root_substitution() {
    let fixture = Fixture::new();
    assert!(
        fixture
            .store()
            .replace_with_hook("sample", &fixture.source, &|_| true, &|phase| {
                if phase == MutableReplacePhase::ReplacementPublished {
                    Err(MutableError::Invalid)
                } else {
                    Ok(())
                }
            })
            .is_err()
    );
    let root = fixture
        .base
        .join("history-home/.noko/workflow-history/sample");
    let original = fixture.base.join("history-original");
    fs::rename(&root, &original).unwrap();
    fs::create_dir(&root).unwrap();
    let before = contents(&fixture.registry);
    assert!(fixture.store().open("sample", &|_| true).is_err());
    assert_eq!(contents(&fixture.registry), before);
    fs::remove_dir(&root).unwrap();
    fs::rename(&original, &root).unwrap();
    assert!(fixture.store().open("sample", &|_| true).is_ok());
}
