use std::{
    path::{Component, Path, PathBuf},
    sync::Arc,
};

use noko_clock::Clock;
use noko_dirtxn::pinfs::PinnedRoot;
use noko_fsafe::{FaultHooks, FsafeError, Root};
use noko_routine::{OverlapSettings, RoutineFilter, RoutineRecord, RoutineStatus};
use serde_json::{Value, json};

use super::set_overlap_policy;

const EVENT_FILE_LIMIT: u64 = 1024 * 1024;

/// Consumer-owned persistence. Each failed mutation must leave the record unchanged.
pub trait RoutineStore {
    /// Root consumed by event workers when they open the routine store.
    fn routine_store_root(&self) -> &str;
    fn load(&self, id: &str) -> Result<Option<RoutineRecord>, String>;
    fn list(&self, filter: &RoutineFilter) -> Result<Vec<RoutineRecord>, String>;
    /// Immutable identity that created this routine, if available.
    fn owner(&self, _id: &str) -> Result<Option<String>, String> {
        Ok(None)
    }
    /// Atomically replace the exact expected record (or absence); conflict must not mutate it.
    fn compare_write(
        &mut self,
        id: &str,
        expected: Option<&RoutineRecord>,
        replacement: Option<&RoutineRecord>,
    ) -> Result<(), String>;
}

struct LockedRoot {
    root: PinnedRoot,
    configured: PathBuf,
    _lock: noko_flock::LockFile,
    identity: noko_fsafe::Identity,
}

impl LockedRoot {
    fn validate(&self) -> Result<(), RoutineServiceError> {
        validate_event_root(&self.root, &self.configured)?;
        let info = self
            .root
            .root()
            .stat_at(".routine.lock")
            .map_err(fs_error)?
            .info;
        if info.identity != self.identity || info.nlink != 1 {
            return Err(RoutineServiceError("routine lock identity changed".into()));
        }
        Ok(())
    }
}

fn validate_event_root(root: &PinnedRoot, configured: &Path) -> Result<(), RoutineServiceError> {
    root.require_configured_path_identity().map_err(fs_error)?;
    // Follow the caller's aliases only to compare the current directory identity.
    let current = Root::open(configured, false, None).map_err(fs_error)?;
    if current.identity() != root.root().identity() {
        return Err(fs_error(FsafeError::IdentityChanged));
    }
    Ok(())
}

/// Workflow deactivation supplied by the registry consumer.
pub trait Activator {
    fn deactivate(&self, workflow: &str) -> Result<(), String>;

    /// Validate a routine's eventual deactivation target before creating it.
    fn validate_deactivation_target(&self, _workflow: &str) -> Result<(), String> {
        Ok(())
    }

    /// Authorize a host-authenticated principal against the durable routine owner.
    fn authorize_owned_deactivation(
        &self,
        _workflow: &str,
        _principal: &str,
        _owner: Option<&str>,
    ) -> Result<(), String> {
        Err("routine deactivation requires owner authority".into())
    }

    /// Deactivate using the same authenticated owner evidence.
    fn deactivate_owned(
        &self,
        _workflow: &str,
        _principal: &str,
        _owner: Option<&str>,
    ) -> Result<(), String> {
        Err("routine deactivation requires owner authority".into())
    }

    /// Supply the locked routine owner to a request-scoped activator.
    fn authorize_routine(&self, workflow: &str, _owner: Option<&str>) -> Result<(), String> {
        self.authorize_deactivation(workflow)
    }

    /// Deactivate after routine authorization.
    fn deactivate_routine(&self, workflow: &str, _owner: Option<&str>) -> Result<(), String> {
        self.deactivate(workflow)
    }

    /// Authorize deactivation before completing a routine.
    fn authorize_deactivation(&self, workflow: &str) -> Result<(), String> {
        self.validate_deactivation_target(workflow)
    }
}

/// Routine operation failure, including preserved recovery evidence when applicable.
#[derive(Debug, thiserror::Error)]
#[error("{0}")]
pub struct RoutineServiceError(pub String);

/// Updated record and operational diagnostics.
#[derive(Debug, Clone)]
pub struct RoutineMutationResult {
    pub routine: RoutineRecord,
    pub diagnostics: Vec<String>,
}

/// Coordinates a consumer-owned store with files under a pinned event root.
pub struct RoutineService<'a> {
    store: &'a mut dyn RoutineStore,
    root: PathBuf,
    clock: &'a dyn Clock,
    activator: Option<&'a dyn Activator>,
    bot_exists: Option<&'a dyn Fn(&str) -> bool>,
    hooks: Option<Arc<dyn FaultHooks>>,
}

impl<'a> RoutineService<'a> {
    pub fn new(
        store: &'a mut dyn RoutineStore,
        event_root: &Path,
        clock: &'a dyn Clock,
        activator: Option<&'a dyn Activator>,
        bot_exists: Option<&'a dyn Fn(&str) -> bool>,
    ) -> Self {
        Self {
            store,
            root: event_root.to_path_buf(),
            clock,
            activator,
            bot_exists,
            hooks: None,
        }
    }

    /// Install filesystem fault hooks for deterministic failure testing.
    pub fn with_fault_hooks(mut self, hooks: Arc<dyn FaultHooks>) -> Self {
        self.hooks = Some(hooks);
        self
    }

    pub fn get(&self, id: &str) -> Result<RoutineRecord, RoutineServiceError> {
        valid_id(id)?;
        self.store
            .load(id)
            .map_err(RoutineServiceError)?
            .ok_or_else(|| RoutineServiceError(format!("routine not found: {id}")))
    }

    pub fn list(&self) -> Result<Vec<RoutineRecord>, RoutineServiceError> {
        self.list_filtered(&RoutineFilter::default())
    }

    pub fn list_filtered(
        &self,
        filter: &RoutineFilter,
    ) -> Result<Vec<RoutineRecord>, RoutineServiceError> {
        filter
            .validate()
            .map_err(|error| RoutineServiceError(error.to_string()))?;
        self.store.list(filter).map_err(RoutineServiceError)
    }

    pub fn create(
        &mut self,
        record: RoutineRecord,
    ) -> Result<RoutineMutationResult, RoutineServiceError> {
        self.validate(&record)?;
        let lock = self.lock()?;
        if record.deactivate_workflow_on_completion
            && let Some(activator) = self.activator
        {
            activator
                .validate_deactivation_target(&record.workflow)
                .map_err(RoutineServiceError)?;
        }
        if self
            .store
            .load(&record.id)
            .map_err(RoutineServiceError)?
            .is_some()
        {
            return Err(RoutineServiceError("routine already exists".into()));
        }
        let enabled = record.status == RoutineStatus::Active;
        let source = json!({"id": format!("{}-cron", record.id), "kind":"cron", "schedule":record.schedule, "timezone":record.timezone, "enabled":enabled});
        let mut binding = json!({"id":format!("{}-binding",record.id),"sourceId":format!("{}-cron",record.id),"eventType":"cron.tick","workflowName":record.workflow,"routineId":record.id,"enabled":enabled,"inputMapping":{"mode":"template","template":{"routineId":record.id,"routineName":record.name,"task":record.task,"scheduledAt":"{{event.input.scheduledAt}}","scheduledLocalTime":"{{event.input.scheduledLocalTime}}","previousScheduledAt":"{{event.input.previousScheduledAt}}","previousScheduledLocalTime":"{{event.input.previousScheduledLocalTime}}","firedAt":"{{event.input.firedAt}}","timezone":"{{event.input.timezone}}"},"mirrorToHumanInput":false}});
        binding["routineStoreRoot"] = Value::String(self.store.routine_store_root().to_owned());
        if let Some(criteria) = &record.completion_criteria {
            binding["inputMapping"]["template"]["completionCriteria"] =
                Value::String(criteria.clone());
        }
        if let Some(overlap) = &record.overlap {
            set_overlap_policy(&mut binding, overlap)
                .map_err(|_| RoutineServiceError("invalid overlap".into()))?;
        }
        self.apply(
            &lock,
            record,
            None,
            (Some(source), Some(binding)),
            None,
            false,
        )
    }

    pub fn set_status(
        &mut self,
        id: &str,
        status: RoutineStatus,
    ) -> Result<RoutineMutationResult, RoutineServiceError> {
        if status == RoutineStatus::Completed {
            return Err(RoutineServiceError("use complete".into()));
        }
        let lock = self.lock()?;
        let mut record = self.get(id)?;
        let expected = record.clone();
        record.status = status;
        if status == RoutineStatus::Active {
            record.completed_at = None;
            record.completion_note = None;
        }
        record.updated_at = self.clock.now();
        let (mut source, mut binding, original) = self.read_pair(&lock, id)?;
        set_enabled(&mut source, status == RoutineStatus::Active)?;
        set_enabled(&mut binding, status == RoutineStatus::Active)?;
        self.apply(
            &lock,
            record,
            Some(&expected),
            (Some(source), Some(binding)),
            Some(original),
            false,
        )
    }

    pub fn complete(&mut self, id: &str) -> Result<RoutineMutationResult, RoutineServiceError> {
        self.complete_with_note(id, None)
    }

    /// Complete the management lifecycle, recording the note and disabling event files.
    pub fn complete_with_note(
        &mut self,
        id: &str,
        note: Option<String>,
    ) -> Result<RoutineMutationResult, RoutineServiceError> {
        let lock = self.lock()?;
        let mut record = self.get(id)?;
        let owner = self.store.owner(id).map_err(RoutineServiceError)?;
        if record.deactivate_workflow_on_completion
            && let Some(activator) = self.activator
        {
            activator
                .authorize_routine(&record.workflow, owner.as_deref())
                .map_err(RoutineServiceError)?;
        }
        let expected = record.clone();
        record.status = RoutineStatus::Completed;
        record.updated_at = self.clock.now();
        record.completed_at = Some(record.updated_at);
        record.completion_note = note;
        let (mut source, mut binding, original) = self.read_pair(&lock, id)?;
        set_enabled(&mut source, false)?;
        set_enabled(&mut binding, false)?;
        let mut result = self.apply(
            &lock,
            record,
            Some(&expected),
            (Some(source), Some(binding)),
            Some(original),
            false,
        )?;
        drop(lock);
        if result.routine.deactivate_workflow_on_completion {
            match self.activator {
                Some(activator) => {
                    match activator.deactivate_routine(&result.routine.workflow, owner.as_deref()) {
                        Ok(()) => result
                            .diagnostics
                            .push(format!("workflow={} deactivated", result.routine.workflow)),
                        Err(error) => result
                            .diagnostics
                            .push(format!("workflow-deactivation-failed={error}")),
                    }
                }
                None => result
                    .diagnostics
                    .push("workflow-deactivation-failed=no activator configured".into()),
            }
        }
        Ok(result)
    }

    /// Delete the record and both event files, restoring preimages on failure.
    pub fn delete(&mut self, id: &str) -> Result<RoutineMutationResult, RoutineServiceError> {
        let lock = self.lock()?;
        let record = self.get(id)?;
        let (_, _, original) = self.read_pair(&lock, id)?;
        self.apply(
            &lock,
            record.clone(),
            Some(&record),
            (None, None),
            Some(original),
            false,
        )
    }

    pub fn set_overlap(
        &mut self,
        id: &str,
        settings: &OverlapSettings,
    ) -> Result<RoutineMutationResult, RoutineServiceError> {
        if settings.policy.is_none()
            && (settings.max_queued_runs.is_some() || settings.max_concurrent_runs.is_some())
        {
            return Err(RoutineServiceError("caps require an overlap policy".into()));
        }
        let lock = self.lock()?;
        let mut record = self.get(id)?;
        let expected = record.clone();
        let (source, mut binding, original) = self.read_pair(&lock, id)?;
        set_overlap_policy(&mut binding, settings)
            .map_err(|_| RoutineServiceError("invalid overlap".into()))?;
        record.overlap = if settings.policy.is_none() {
            None
        } else {
            Some(settings.clone())
        };
        record.updated_at = self.clock.now();
        self.apply(
            &lock,
            record,
            Some(&expected),
            (Some(source), Some(binding)),
            Some(original),
            true,
        )
    }

    fn validate(&self, record: &RoutineRecord) -> Result<(), RoutineServiceError> {
        valid_id(&record.id)?;
        if record.name.trim().is_empty()
            || record.task.trim().is_empty()
            || record.workflow.trim().is_empty()
        {
            return Err(RoutineServiceError(
                "name, task and workflow are required".into(),
            ));
        }
        if !Path::new(&record.workflow)
            .components()
            .all(|c| matches!(c, Component::Normal(_)))
        {
            return Err(RoutineServiceError("invalid workflow identifier".into()));
        }
        noko_cron::Schedule::parse(&record.schedule)
            .map_err(|e| RoutineServiceError(e.to_string()))?;
        if let Some(zone) = &record.timezone {
            let zone = zone
                .parse()
                .map_err(|_| RoutineServiceError("invalid timezone".into()))?;
            let _ = noko_cron::Schedule::parse(&record.schedule)
                .map_err(|e| RoutineServiceError(e.to_string()))?
                .previous_occurrence(self.clock.now(), zone);
        }
        if let (Some(id), Some(exists)) = (&record.bot_id, self.bot_exists)
            && !exists(id)
        {
            return Err(RoutineServiceError("bot not found".into()));
        }
        if let Some(settings) = &record.overlap {
            let mut value = json!({});
            set_overlap_policy(&mut value, settings)
                .map_err(|_| RoutineServiceError("invalid overlap".into()))?;
            if settings.policy.is_none()
                && (settings.max_queued_runs.is_some() || settings.max_concurrent_runs.is_some())
            {
                return Err(RoutineServiceError("caps require an overlap policy".into()));
            }
        }
        Ok(())
    }

    fn open(&self, create: bool) -> Result<PinnedRoot, RoutineServiceError> {
        PinnedRoot::open_from_slash(&self.root, create, self.hooks.clone()).map_err(fs_error)
    }

    fn lock(&self) -> Result<LockedRoot, RoutineServiceError> {
        let root = self.open(true)?;
        validate_event_root(&root, &self.root)?;
        let (file, identity) = root
            .root()
            .open_lock_file(".routine.lock", 0o600)
            .map_err(fs_error)?;
        if identity.nlink != 1 {
            return Err(RoutineServiceError(
                "routine lock has multiple links".into(),
            ));
        }
        let lock = noko_flock::LockFile::from_file(file);
        lock.lock(noko_flock::LockMode::Exclusive)
            .map_err(|e| RoutineServiceError(e.to_string()))?;
        let locked = LockedRoot {
            root,
            configured: self.root.clone(),
            _lock: lock,
            identity: identity.identity,
        };
        locked.validate()?;
        Ok(locked)
    }

    fn read_pair(
        &self,
        lock: &LockedRoot,
        id: &str,
    ) -> Result<(Value, Value, [Vec<u8>; 2]), RoutineServiceError> {
        valid_id(id)?;
        lock.validate()?;
        let root = &lock.root;
        let (source, binding) = names(id);
        let source = read_optional(root, &source)?
            .ok_or_else(|| RoutineServiceError("missing source".into()))?;
        let binding = read_optional(root, &binding)?
            .ok_or_else(|| RoutineServiceError("missing binding".into()))?;
        let source_value = serde_json::from_slice(&source)
            .map_err(|e| RoutineServiceError(format!("invalid source: {e}")))?;
        let binding_value = serde_json::from_slice(&binding)
            .map_err(|e| RoutineServiceError(format!("invalid binding: {e}")))?;
        Ok((source_value, binding_value, [source, binding]))
    }

    fn apply(
        &mut self,
        lock: &LockedRoot,
        record: RoutineRecord,
        expected: Option<&RoutineRecord>,
        replacements: (Option<Value>, Option<Value>),
        original: Option<[Vec<u8>; 2]>,
        preserve_source: bool,
    ) -> Result<RoutineMutationResult, RoutineServiceError> {
        lock.validate()?;
        let root = &lock.root;
        for dir in ["sources", "bindings", ".routine-recovery"] {
            match root.root().mkdir_at(dir, 0o700) {
                Ok(()) | Err(FsafeError::AlreadyExists) => {}
                Err(FsafeError::Io { source, .. })
                    if source.kind() == std::io::ErrorKind::AlreadyExists => {}
                Err(e) => return Err(fs_error(e)),
            }
            root.root().open_dir(dir).map_err(fs_error)?;
        }
        if !root
            .root()
            .names_at(".routine-recovery")
            .map_err(fs_error)?
            .is_empty()
        {
            return Err(RoutineServiceError(
                "pending routine recovery evidence".into(),
            ));
        }
        let (source_name, binding_name) = names(&record.id);
        let paths = [source_name, binding_name];
        let before = [
            read_optional(root, &paths[0])?,
            read_optional(root, &paths[1])?,
        ];
        if original.is_none() && before.iter().any(Option::is_some) {
            return Err(RoutineServiceError("event file already exists".into()));
        }
        if let Some(original) = &original
            && (before[0].as_ref() != Some(&original[0])
                || before[1].as_ref() != Some(&original[1]))
        {
            return Err(RoutineServiceError(
                "event file changed during mutation".into(),
            ));
        }
        let (source, binding) = replacements;
        let deleting = source.is_none() && binding.is_none();
        let after = [
            if preserve_source {
                before[0].clone()
            } else {
                encode(source)?
            },
            encode(binding)?,
        ];
        for (path, image) in paths.iter().zip(&after) {
            if image
                .as_ref()
                .is_some_and(|bytes| bytes.len() as u64 > EVENT_FILE_LIMIT)
            {
                return Err(RoutineServiceError(format!(
                    "event file exceeds {EVENT_FILE_LIMIT} byte limit: {path}"
                )));
            }
        }
        let recovery = format!(".routine-recovery/{}.json", uuid::Uuid::new_v4());
        let evidence = serde_json::to_vec(
            &json!({"paths":paths,"before":before,"after":after,"record":record}),
        )
        .map_err(|e| RoutineServiceError(e.to_string()))?;
        lock.validate()?;
        root.root()
            .write_atomic(&recovery, &evidence, 0o600)
            .map_err(fs_error)?;
        let mut attempted = [false; 2];
        let result = (|| {
            for i in 0..2 {
                lock.validate()?;
                if read_optional(root, &paths[i])? != before[i] {
                    return Err(RoutineServiceError(
                        "event file changed during mutation".into(),
                    ));
                }
                if before[i] == after[i] {
                    continue;
                }
                // A helper may return an error after the rename has committed.
                attempted[i] = true;
                match &after[i] {
                    Some(bytes) => root.root().write_atomic(&paths[i], bytes, 0o600),
                    None => root.root().unlink_at(&paths[i]),
                }
                .map_err(fs_error)?;
            }
            lock.validate()?;
            for i in 0..2 {
                if read_optional(root, &paths[i])? != after[i] {
                    return Err(RoutineServiceError(
                        "event file changed during mutation".into(),
                    ));
                }
            }
            lock.validate()?;
            self.store
                .compare_write(
                    &record.id,
                    expected,
                    if deleting { None } else { Some(&record) },
                )
                .map_err(RoutineServiceError)
        })();
        if let Err(error) = result {
            let mut restored = true;
            for i in 0..2 {
                let current = read_optional(root, &paths[i]);
                if current.as_ref().is_ok_and(|v| *v == before[i]) {
                    continue;
                }
                if !attempted[i] || !current.as_ref().is_ok_and(|v| *v == after[i]) {
                    restored = false;
                    continue;
                }
                let outcome = match &before[i] {
                    Some(bytes) => root.root().write_atomic(&paths[i], bytes, 0o600),
                    None => root.root().unlink_at(&paths[i]),
                };
                if outcome.is_err()
                    || read_optional(root, &paths[i]).ok().as_ref() != Some(&before[i])
                {
                    restored = false;
                }
            }
            if restored {
                let _ = root.root().unlink_at(&recovery);
                return Err(error);
            }
            return Err(RoutineServiceError(format!(
                "{error}; rollback unverified; preserved {recovery}"
            )));
        }
        let mut diagnostics = Vec::new();
        if let Err(error) = root.root().unlink_at(&recovery) {
            diagnostics.push(format!(
                "recovery-cleanup-failed={error}; preserved {recovery}"
            ));
        }
        Ok(RoutineMutationResult {
            routine: record,
            diagnostics,
        })
    }
}

fn fs_error(error: FsafeError) -> RoutineServiceError {
    RoutineServiceError(error.to_string())
}
fn valid_id(id: &str) -> Result<(), RoutineServiceError> {
    if id.is_empty()
        || !id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return Err(RoutineServiceError("invalid routine identifier".into()));
    }
    Ok(())
}
fn names(id: &str) -> (String, String) {
    (
        format!("sources/{id}-cron.json"),
        format!("bindings/{id}-binding.json"),
    )
}
fn read_optional(root: &PinnedRoot, name: &str) -> Result<Option<Vec<u8>>, RoutineServiceError> {
    match root.root().read_file(name, EVENT_FILE_LIMIT) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
            Ok(None)
        }
        Err(e) => Err(fs_error(e)),
    }
}
fn encode(value: Option<Value>) -> Result<Option<Vec<u8>>, RoutineServiceError> {
    value
        .map(|mut value| {
            value.sort_all_objects();
            serde_json::to_vec_pretty(&value).map_err(|e| RoutineServiceError(e.to_string()))
        })
        .transpose()
}
fn set_enabled(value: &mut Value, enabled: bool) -> Result<(), RoutineServiceError> {
    value
        .as_object_mut()
        .ok_or_else(|| RoutineServiceError("event file is not an object".into()))?
        .insert("enabled".into(), Value::Bool(enabled));
    Ok(())
}

#[cfg(test)]
mod canonical_routine_tests {
    #[test]
    fn sorts_nested_event_objects() {
        let value = serde_json::from_str(r#"{"z":{"z":1,"a":2},"a":0}"#).unwrap();
        assert_eq!(
            super::encode(Some(value)).unwrap().unwrap(),
            b"{\n  \"a\": 0,\n  \"z\": {\n    \"a\": 2,\n    \"z\": 1\n  }\n}"
        );
    }
}
