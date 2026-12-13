use std::{
    cell::{Cell, RefCell},
    collections::BTreeMap,
    fs,
    path::Path,
};

use noko_clock::SystemClock;
use noko_registry::routine::{Activator, RoutineService, RoutineStore};
use noko_routine::{OverlapSettings, RoutineFilter, RoutineRecord, RoutineStatus};
use serde_json::{Value, json};
use tempfile::TempDir;

#[derive(Default)]
struct Store {
    records: RefCell<BTreeMap<String, RoutineRecord>>,
    fail_save: Cell<bool>,
    fail_delete: Cell<bool>,
    conflict: Cell<bool>,
    mutate_on_failure: RefCell<Option<std::path::PathBuf>>,
}
impl RoutineStore for Store {
    fn routine_store_root(&self) -> &str {
        "test-routine-store"
    }
    fn load(&self, id: &str) -> Result<Option<RoutineRecord>, String> {
        Ok(self.records.borrow().get(id).cloned())
    }
    fn compare_write(
        &mut self,
        id: &str,
        expected: Option<&RoutineRecord>,
        replacement: Option<&RoutineRecord>,
    ) -> Result<(), String> {
        if replacement.is_some() && self.fail_save.replace(false) {
            if let Some(path) = self.mutate_on_failure.borrow_mut().take() {
                fs::write(path, b"external change").unwrap();
            }
            return Err("injected save failure".into());
        }
        if replacement.is_none() && self.fail_delete.replace(false) {
            return Err("injected delete failure".into());
        }
        let mut records = self.records.borrow_mut();
        if self.conflict.replace(false) {
            records.get_mut(id).unwrap().name = "concurrent".into();
        }
        if records.get(id) != expected {
            return Err("store conflict".into());
        }
        match replacement {
            Some(record) => {
                records.insert(id.to_owned(), record.clone());
            }
            None => {
                records.remove(id);
            }
        }
        Ok(())
    }
    fn list(&self, filter: &RoutineFilter) -> Result<Vec<RoutineRecord>, String> {
        Ok(self
            .records
            .borrow()
            .values()
            .filter(|record| {
                filter.status.is_none_or(|status| record.status == status)
                    && filter
                        .workflow
                        .as_ref()
                        .is_none_or(|workflow| record.workflow == *workflow)
            })
            .take(filter.limit.map_or(usize::MAX, |limit| limit as usize))
            .cloned()
            .collect())
    }
}
struct FailingActivator;
impl Activator for FailingActivator {
    fn deactivate(&self, _workflow: &str) -> Result<(), String> {
        Err("injected activation failure".into())
    }
}
fn record() -> RoutineRecord {
    let now = chrono::Utc::now();
    RoutineRecord {
        id: "routine-test".into(),
        name: "Test".into(),
        task: "Run".into(),
        schedule: "0 * * * * *".into(),
        workflow: "workflow".into(),
        bot_id: None,
        remote: None,
        completion_criteria: None,
        timezone: Some("UTC".into()),
        deactivate_workflow_on_completion: true,
        overlap: None,
        instruction: None,
        status: RoutineStatus::Active,
        completed_at: None,
        completion_note: None,
        last_run_at: None,
        run_count: 0,
        created_at: now,
        updated_at: now,
    }
}
fn file(root: &Path, directory: &str, suffix: &str) -> std::path::PathBuf {
    root.join(directory)
        .join(format!("routine-test-{suffix}.json"))
}
fn read_json(path: &Path) -> Value {
    serde_json::from_slice(&fs::read(path).unwrap()).unwrap()
}

#[test]
fn routine_lifecycle_preserves_manual_binding_and_reports_activation_failure() {
    let root = TempDir::new().unwrap();
    let event_root = root.path().canonicalize().unwrap();
    let mut store = Store::default();
    let clock = SystemClock;
    let activator = FailingActivator;
    let mut service = RoutineService::new(&mut store, &event_root, &clock, Some(&activator), None);
    service.create(record()).unwrap();
    let source = file(root.path(), "sources", "cron");
    let binding = file(root.path(), "bindings", "binding");
    let source_value = read_json(&source);
    let source_before_overlap = serde_json::to_vec(&source_value).unwrap();
    fs::write(&source, &source_before_overlap).unwrap();
    let mut value = read_json(&binding);
    value["manual"] = json!({"note":"keep"});
    fs::write(&binding, serde_json::to_vec(&value).unwrap()).unwrap();
    #[cfg(unix)]
    let source_inode = {
        use std::os::unix::fs::MetadataExt;
        fs::metadata(&source).unwrap().ino()
    };
    service
        .set_overlap(
            "routine-test",
            &OverlapSettings {
                policy: Some("queue".into()),
                max_queued_runs: Some(3),
                max_concurrent_runs: None,
            },
        )
        .unwrap();
    assert_eq!(read_json(&binding)["manual"]["note"], "keep");
    assert_eq!(read_json(&binding)["overlapPolicy"], "queue");
    assert_eq!(read_json(&binding)["maxQueuedRuns"], 3);
    assert_eq!(fs::read(&source).unwrap(), source_before_overlap);
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        assert_eq!(fs::metadata(&source).unwrap().ino(), source_inode);
    }
    service
        .set_status("routine-test", RoutineStatus::Disabled)
        .unwrap();
    assert_eq!(read_json(&source)["enabled"], false);
    assert_eq!(read_json(&binding)["enabled"], false);
    service
        .set_status("routine-test", RoutineStatus::Active)
        .unwrap();
    assert_eq!(read_json(&source)["enabled"], true);
    assert_eq!(read_json(&binding)["enabled"], true);
    let result = service.complete("routine-test").unwrap();
    assert_eq!(read_json(&source)["enabled"], false);
    assert_eq!(read_json(&binding)["enabled"], false);
    assert_eq!(
        service.get("routine-test").unwrap().status,
        RoutineStatus::Completed
    );
    assert!(format!("{result:?}").contains("injected activation failure"));
}

#[test]
fn routine_failed_store_update_restores_both_files() {
    let root = TempDir::new().unwrap();
    let event_root = root.path().canonicalize().unwrap();
    let mut store = Store::default();
    let clock = SystemClock;
    {
        let mut service = RoutineService::new(&mut store, &event_root, &clock, None, None);
        service.create(record()).unwrap();
    }
    let source = file(root.path(), "sources", "cron");
    let binding = file(root.path(), "bindings", "binding");
    let before_source = fs::read(&source).unwrap();
    let before_binding = fs::read(&binding).unwrap();
    for operation in 0..3 {
        store.fail_save.set(true);
        let mut service = RoutineService::new(&mut store, &event_root, &clock, None, None);
        let result = match operation {
            0 => service.set_status("routine-test", RoutineStatus::Disabled),
            1 => service.complete("routine-test"),
            _ => service.set_overlap(
                "routine-test",
                &OverlapSettings {
                    policy: Some("queue".into()),
                    max_queued_runs: Some(2),
                    max_concurrent_runs: None,
                },
            ),
        };
        assert!(result.is_err(), "operation {operation}");
        assert_eq!(fs::read(&source).unwrap(), before_source);
        assert_eq!(fs::read(&binding).unwrap(), before_binding);
        assert_eq!(
            service.get("routine-test").unwrap().status,
            RoutineStatus::Active
        );
        assert!(service.get("routine-test").unwrap().overlap.is_none());
    }
}

#[test]
fn routine_create_rejects_invalid_inputs_without_persistence() {
    let root = TempDir::new().unwrap();
    let event_root = root.path().canonicalize().unwrap();
    let mut store = Store::default();
    let clock = SystemClock;
    let bot_exists = |_: &str| false;
    let mut service = RoutineService::new(&mut store, &event_root, &clock, None, Some(&bot_exists));
    for invalid in [
        {
            let mut r = record();
            r.id = "../escape".into();
            r
        },
        {
            let mut r = record();
            r.schedule = "not cron".into();
            r
        },
        {
            let mut r = record();
            r.timezone = Some("Not/AZone".into());
            r
        },
        {
            let mut r = record();
            r.bot_id = Some("missing".into());
            r
        },
        {
            let mut r = record();
            r.overlap = Some(OverlapSettings {
                policy: Some("queue".into()),
                max_queued_runs: Some(0),
                max_concurrent_runs: None,
            });
            r
        },
    ] {
        assert!(service.create(invalid).is_err());
    }
    assert!(service.list().unwrap().is_empty());
}

#[test]
fn routine_create_store_failure_leaves_no_event_files() {
    let root = TempDir::new().unwrap();
    let event_root = root.path().canonicalize().unwrap();
    let mut store = Store::default();
    store.fail_save.set(true);
    let clock = SystemClock;
    let mut service = RoutineService::new(&mut store, &event_root, &clock, None, None);
    assert!(service.create(record()).is_err());
    assert!(!file(root.path(), "sources", "cron").exists());
    assert!(!file(root.path(), "bindings", "binding").exists());
    assert!(service.list().unwrap().is_empty());
}

#[test]
fn routine_failed_rollback_preserves_external_change_and_recovery_evidence() {
    let root = TempDir::new().unwrap();
    let event_root = root.path().canonicalize().unwrap();
    let mut store = Store::default();
    let clock = SystemClock;
    {
        let mut service = RoutineService::new(&mut store, &event_root, &clock, None, None);
        service.create(record()).unwrap();
    }
    let source = file(root.path(), "sources", "cron");
    let binding = file(root.path(), "bindings", "binding");
    let before_binding = fs::read(&binding).unwrap();
    *store.mutate_on_failure.borrow_mut() = Some(source.clone());
    store.fail_save.set(true);
    let mut service = RoutineService::new(&mut store, &event_root, &clock, None, None);
    assert!(
        service
            .set_status("routine-test", RoutineStatus::Disabled)
            .is_err()
    );
    assert_eq!(fs::read(&source).unwrap(), b"external change");
    assert_eq!(fs::read(&binding).unwrap(), before_binding);
    assert_eq!(
        service.get("routine-test").unwrap().status,
        RoutineStatus::Active
    );
    assert!(
        fs::read_dir(root.path().join(".routine-recovery"))
            .unwrap()
            .next()
            .is_some()
    );
    assert!(
        service
            .set_status("routine-test", RoutineStatus::Disabled)
            .is_err()
    );
    assert_eq!(fs::read(&source).unwrap(), b"external change");
    assert!(
        fs::read_dir(root.path().join(".routine-recovery"))
            .unwrap()
            .next()
            .is_some()
    );
}

struct FailAfterRename {
    target: &'static str,
    fired: std::sync::atomic::AtomicBool,
}
impl noko_fsafe::FaultHooks for FailAfterRename {
    fn at(&self, point: noko_fsafe::FaultPoint, path: &str) -> Result<(), noko_fsafe::FsafeError> {
        use std::sync::atomic::Ordering;
        if point == noko_fsafe::FaultPoint::AfterRename
            && path == self.target
            && !self.fired.swap(true, Ordering::SeqCst)
        {
            return Err(noko_fsafe::FsafeError::FaultInjected(
                point,
                "injected".into(),
            ));
        }
        Ok(())
    }
}

#[test]
fn routine_public_mutations_rollback_each_event_write_failure() {
    for target in [
        "sources/routine-test-cron.json",
        "bindings/routine-test-binding.json",
    ] {
        for operation in 0..4 {
            if operation == 3 && target.starts_with("sources/") {
                continue;
            }
            let root = TempDir::new().unwrap();
            let event_root = root.path().canonicalize().unwrap();
            let mut store = Store::default();
            let clock = SystemClock;
            if operation != 0 {
                RoutineService::new(&mut store, &event_root, &clock, None, None)
                    .create(record())
                    .unwrap();
            }
            let source = file(root.path(), "sources", "cron");
            let binding = file(root.path(), "bindings", "binding");
            let before_source = fs::read(&source).ok();
            let before_binding = fs::read(&binding).ok();
            let hook = std::sync::Arc::new(FailAfterRename {
                target,
                fired: false.into(),
            });
            let mut service = RoutineService::new(&mut store, &event_root, &clock, None, None)
                .with_fault_hooks(hook.clone());
            let result = match operation {
                0 => service.create(record()),
                1 => service.set_status("routine-test", RoutineStatus::Disabled),
                2 => service.complete("routine-test"),
                _ => service.set_overlap(
                    "routine-test",
                    &OverlapSettings {
                        policy: Some("queue".into()),
                        max_queued_runs: Some(2),
                        max_concurrent_runs: None,
                    },
                ),
            };
            assert!(result.is_err(), "{target} operation {operation}");
            assert!(hook.fired.load(std::sync::atomic::Ordering::SeqCst));
            assert_eq!(fs::read(&source).ok(), before_source);
            assert_eq!(fs::read(&binding).ok(), before_binding);
            if operation == 0 {
                assert!(service.list().unwrap().is_empty());
            } else {
                assert_eq!(
                    service.get("routine-test").unwrap().status,
                    RoutineStatus::Active
                );
                assert!(service.get("routine-test").unwrap().overlap.is_none());
            }
        }
    }
}

#[test]
fn routine_delete_rolls_back_on_store_failure_then_removes_all() {
    let root = TempDir::new().unwrap();
    let event_root = root.path().canonicalize().unwrap();
    let mut store = Store::default();
    let clock = SystemClock;
    {
        let mut service = RoutineService::new(&mut store, &event_root, &clock, None, None);
        service.create(record()).unwrap();
    }
    let source = file(root.path(), "sources", "cron");
    let binding = file(root.path(), "bindings", "binding");
    let before_source = fs::read(&source).unwrap();
    let before_binding = fs::read(&binding).unwrap();
    assert_eq!(
        read_json(&binding)["routineStoreRoot"],
        "test-routine-store"
    );
    store.fail_delete.set(true);
    let mut service = RoutineService::new(&mut store, &event_root, &clock, None, None);
    assert!(service.delete("routine-test").is_err());
    assert_eq!(fs::read(&source).unwrap(), before_source);
    assert_eq!(fs::read(&binding).unwrap(), before_binding);
    assert!(service.get("routine-test").is_ok());
    service.delete("routine-test").unwrap();
    assert!(!source.exists());
    assert!(!binding.exists());
    assert!(service.get("routine-test").is_err());
}

#[test]
fn routine_store_conflict_rolls_back_files() {
    let root = TempDir::new().unwrap();
    let event_root = root.path().canonicalize().unwrap();
    let mut store = Store::default();
    let clock = SystemClock;
    RoutineService::new(&mut store, &event_root, &clock, None, None)
        .create(record())
        .unwrap();
    let source = file(&event_root, "sources", "cron");
    let binding = file(&event_root, "bindings", "binding");
    let before = (fs::read(&source).unwrap(), fs::read(&binding).unwrap());
    store.conflict.set(true);
    let mut service = RoutineService::new(&mut store, &event_root, &clock, None, None);
    assert!(
        service
            .set_status("routine-test", RoutineStatus::Disabled)
            .is_err()
    );
    assert_eq!(
        (fs::read(source).unwrap(), fs::read(binding).unwrap()),
        before
    );
    assert_eq!(service.get("routine-test").unwrap().name, "concurrent");
}

struct EditAfterWrite {
    action: std::sync::Mutex<Option<Box<dyn FnOnce() + Send>>>,
    target: &'static str,
}
impl noko_fsafe::FaultHooks for EditAfterWrite {
    fn at(&self, point: noko_fsafe::FaultPoint, path: &str) -> Result<(), noko_fsafe::FsafeError> {
        if point == noko_fsafe::FaultPoint::AfterRename
            && path == self.target
            && let Some(action) = self.action.lock().unwrap().take()
        {
            action();
        }
        Ok(())
    }
}

#[test]
fn routine_manual_edit_of_unchanged_source_prevents_store_commit() {
    let root = TempDir::new().unwrap();
    let event_root = root.path().canonicalize().unwrap();
    let mut store = Store::default();
    let clock = SystemClock;
    RoutineService::new(&mut store, &event_root, &clock, None, None)
        .create(record())
        .unwrap();
    let source = file(&event_root, "sources", "cron");
    let binding = file(&event_root, "bindings", "binding");
    let before_binding = fs::read(&binding).unwrap();
    let path = source.clone();
    let hook = EditAfterWrite {
        target: "bindings/routine-test-binding.json",
        action: std::sync::Mutex::new(Some(Box::new(move || {
            fs::write(path, b"manual edit").unwrap()
        }))),
    };
    let mut service = RoutineService::new(&mut store, &event_root, &clock, None, None)
        .with_fault_hooks(std::sync::Arc::new(hook));
    assert!(
        service
            .set_overlap(
                "routine-test",
                &OverlapSettings {
                    policy: Some("queue".into()),
                    max_queued_runs: Some(2),
                    max_concurrent_runs: None
                }
            )
            .is_err()
    );
    assert_eq!(fs::read(source).unwrap(), b"manual edit");
    assert_eq!(fs::read(binding).unwrap(), before_binding);
    assert!(service.get("routine-test").unwrap().overlap.is_none());
    assert!(
        fs::read_dir(event_root.join(".routine-recovery"))
            .unwrap()
            .next()
            .is_some()
    );
}

#[test]
fn routine_root_replacement_during_locked_mutation_preserves_both_roots() {
    let parent = TempDir::new().unwrap();
    let parent_path = parent.path().canonicalize().unwrap();
    let event_root = parent_path.join("events");
    let moved = parent_path.join("moved");
    fs::create_dir(&event_root).unwrap();
    let mut store = Store::default();
    let clock = SystemClock;
    RoutineService::new(&mut store, &event_root, &clock, None, None)
        .create(record())
        .unwrap();
    let before_source = fs::read(file(&event_root, "sources", "cron")).unwrap();
    let before_binding = fs::read(file(&event_root, "bindings", "binding")).unwrap();
    let from = event_root.clone();
    let to = moved.clone();
    let hook = EditAfterWrite {
        target: "sources/routine-test-cron.json",
        action: std::sync::Mutex::new(Some(Box::new(move || {
            fs::rename(&from, &to).unwrap();
            fs::create_dir(&from).unwrap();
            fs::write(from.join("sentinel"), b"new root").unwrap();
        }))),
    };
    let mut service = RoutineService::new(&mut store, &event_root, &clock, None, None)
        .with_fault_hooks(std::sync::Arc::new(hook));
    assert!(
        service
            .set_status("routine-test", RoutineStatus::Disabled)
            .is_err()
    );
    assert_eq!(
        fs::read(file(&moved, "sources", "cron")).unwrap(),
        before_source
    );
    assert_eq!(
        fs::read(file(&moved, "bindings", "binding")).unwrap(),
        before_binding
    );
    assert_eq!(fs::read(event_root.join("sentinel")).unwrap(), b"new root");
    assert_eq!(fs::read_dir(&event_root).unwrap().count(), 1);
    assert_eq!(
        service.get("routine-test").unwrap().status,
        RoutineStatus::Active
    );
}

#[cfg(unix)]
#[test]
fn routine_validates_the_current_configured_event_root_alias() {
    use std::os::unix::fs::symlink;
    let directory = TempDir::new().unwrap();
    let parent = directory.path().canonicalize().unwrap();
    let original = parent.join("events-original");
    let replacement = parent.join("events-replacement");
    let alias = parent.join("configured-events");
    fs::create_dir(&original).unwrap();
    fs::create_dir(&replacement).unwrap();
    fs::write(replacement.join("sentinel"), b"untouched replacement").unwrap();
    symlink(&original, &alias).unwrap();

    let mut store = Store::default();
    let clock = SystemClock;
    RoutineService::new(&mut store, &alias, &clock, None, None)
        .create(record())
        .unwrap();

    let same_name = alias.clone();
    let keep_target = EditAfterWrite {
        target: "sources/routine-test-cron.json",
        action: std::sync::Mutex::new(Some(Box::new(move || {
            fs::remove_file(&same_name).unwrap();
            symlink("events-original", &same_name).unwrap();
        }))),
    };
    let mut service = RoutineService::new(&mut store, &alias, &clock, None, None)
        .with_fault_hooks(std::sync::Arc::new(keep_target));
    assert_eq!(
        service
            .set_status("routine-test", RoutineStatus::Disabled)
            .unwrap()
            .routine
            .status,
        RoutineStatus::Disabled
    );

    let source = file(&original, "sources", "cron");
    let binding = file(&original, "bindings", "binding");
    let before_source = fs::read(&source).unwrap();
    let before_binding = fs::read(&binding).unwrap();
    let before_record = service.get("routine-test").unwrap();
    let move_alias = alias.clone();
    let retarget = EditAfterWrite {
        target: "sources/routine-test-cron.json",
        action: std::sync::Mutex::new(Some(Box::new(move || {
            fs::remove_file(&move_alias).unwrap();
            symlink("events-replacement", &move_alias).unwrap();
        }))),
    };
    let mut service = RoutineService::new(&mut store, &alias, &clock, None, None)
        .with_fault_hooks(std::sync::Arc::new(retarget));
    let error = service
        .set_status("routine-test", RoutineStatus::Active)
        .unwrap_err();
    assert!(error.to_string().contains("identity changed"));
    assert_eq!(service.get("routine-test").unwrap(), before_record);
    assert_eq!(fs::read(source).unwrap(), before_source);
    assert_eq!(fs::read(binding).unwrap(), before_binding);
    assert_eq!(
        fs::read(replacement.join("sentinel")).unwrap(),
        b"untouched replacement"
    );
    assert_eq!(fs::read_dir(&replacement).unwrap().count(), 1);
}

#[test]
fn routine_keeps_manual_after_image_if_the_binding_write_was_not_attempted() {
    let directory = TempDir::new().unwrap();
    let event_root = directory.path().canonicalize().unwrap();
    let mut store = Store::default();
    let clock = SystemClock;
    let original_record = RoutineService::new(&mut store, &event_root, &clock, None, None)
        .create(record())
        .unwrap()
        .routine;
    let source = file(&event_root, "sources", "cron");
    let binding = file(&event_root, "bindings", "binding");
    let before_source = fs::read(&source).unwrap();
    let before_binding = fs::read(&binding).unwrap();
    let mut manual_binding = read_json(&binding);
    manual_binding["enabled"] = json!(false);
    let manual_binding = serde_json::to_vec_pretty(&manual_binding).unwrap();
    assert_ne!(manual_binding, before_binding);

    let path = binding.clone();
    let manual_write = manual_binding.clone();
    let edit = EditAfterWrite {
        target: "sources/routine-test-cron.json",
        action: std::sync::Mutex::new(Some(Box::new(move || {
            fs::write(path, manual_write).unwrap();
        }))),
    };
    let mut service = RoutineService::new(&mut store, &event_root, &clock, None, None)
        .with_fault_hooks(std::sync::Arc::new(edit));
    let error = service
        .set_status("routine-test", RoutineStatus::Disabled)
        .unwrap_err();
    assert!(
        error
            .to_string()
            .contains("event file changed during mutation")
    );
    assert!(error.to_string().contains("rollback unverified"));
    assert_eq!(service.get("routine-test").unwrap(), original_record);
    assert_eq!(fs::read(source).unwrap(), before_source);
    assert_eq!(fs::read(binding).unwrap(), manual_binding);

    let evidences: Vec<_> = fs::read_dir(event_root.join(".routine-recovery"))
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .collect();
    assert_eq!(evidences.len(), 1);
    let evidence = read_json(&evidences[0]);
    assert_eq!(evidence["before"][1], json!(before_binding));
    assert_eq!(evidence["after"][1], json!(manual_binding));
    assert!(
        service
            .set_status("routine-test", RoutineStatus::Disabled)
            .unwrap_err()
            .to_string()
            .contains("pending routine recovery evidence")
    );
}

#[test]
fn routine_checks_overlap_after_image_before_writing_or_publishing_evidence() {
    const LIMIT: usize = 1024 * 1024;
    let directory = TempDir::new().unwrap();
    let event_root = directory.path().canonicalize().unwrap();
    let mut store = Store::default();
    let clock = SystemClock;
    let mut service = RoutineService::new(&mut store, &event_root, &clock, None, None);
    let before_record = service.create(record()).unwrap().routine;
    let source = file(&event_root, "sources", "cron");
    let binding = file(&event_root, "bindings", "binding");
    let before_source = fs::read(&source).unwrap();
    #[cfg(unix)]
    let source_inode = {
        use std::os::unix::fs::MetadataExt;
        fs::metadata(&source).unwrap().ino()
    };

    let mut binding_value = read_json(&binding);
    assert!(binding_value.get("overlapPolicy").is_none());
    binding_value["manual"] = json!("");
    let empty_size = serde_json::to_vec_pretty(&binding_value).unwrap().len();
    binding_value["manual"] = json!("x".repeat(LIMIT - empty_size));
    let before_binding = serde_json::to_vec_pretty(&binding_value).unwrap();
    assert_eq!(before_binding.len(), LIMIT);
    fs::write(&binding, &before_binding).unwrap();
    let settings = OverlapSettings {
        policy: Some("queue".into()),
        max_queued_runs: Some(2),
        max_concurrent_runs: None,
    };

    let error = service.set_overlap("routine-test", &settings).unwrap_err();
    assert!(
        error
            .to_string()
            .contains("event file exceeds 1048576 byte limit")
    );
    assert!(
        error
            .to_string()
            .contains("bindings/routine-test-binding.json")
    );
    assert_eq!(service.get("routine-test").unwrap(), before_record);
    assert_eq!(fs::read(&source).unwrap(), before_source);
    assert_eq!(fs::read(&binding).unwrap(), before_binding);
    assert_eq!(
        fs::read_dir(event_root.join(".routine-recovery"))
            .unwrap()
            .count(),
        0
    );

    let mut other = record();
    other.id = "unrelated-routine".into();
    service.create(other).unwrap();
    let other = service
        .set_status("unrelated-routine", RoutineStatus::Disabled)
        .unwrap();
    assert_eq!(other.routine.status, RoutineStatus::Disabled);

    let mut enlarged = binding_value.clone();
    enlarged["overlapPolicy"] = json!("queue");
    enlarged["maxQueuedRuns"] = json!(2);
    let growth = serde_json::to_vec_pretty(&enlarged).unwrap().len() - LIMIT;
    assert!(growth > 0);
    let manual = "x".repeat(LIMIT - empty_size - growth);
    binding_value["manual"] = json!(manual);
    fs::write(&binding, serde_json::to_vec_pretty(&binding_value).unwrap()).unwrap();
    let accepted = service.set_overlap("routine-test", &settings).unwrap();
    assert_eq!(accepted.routine.overlap, Some(settings));
    assert_eq!(fs::metadata(&binding).unwrap().len(), LIMIT as u64);
    assert_eq!(read_json(&binding)["manual"], manual);
    assert_eq!(fs::read(&source).unwrap(), before_source);
    assert_eq!(
        fs::read_dir(event_root.join(".routine-recovery"))
            .unwrap()
            .count(),
        0
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        assert_eq!(fs::metadata(&source).unwrap().ino(), source_inode);
    }
}
