//! Durable, fail-closed retirement and restart reconciliation.
use super::*;
use crate::mount_broker::EngineSession;
use crate::mount_stage::{MountRollback, MountStage};

/// Retirement failed while custody remains charged. Retain these witnesses to
/// retry exact stage cleanup before reconciling the durable reservation.
#[derive(Debug)]
pub struct RetirementFailure {
    /// The reason retirement could not be completed.
    pub error: io::Error,
    /// Witnesses for every stage, including any already retired.
    pub stages: Vec<MountRollback>,
}

fn retire_stages(stages: &mut [MountStage]) -> io::Result<()> {
    for stage in stages {
        stage.retire()?;
    }
    Ok(())
}

impl Custody {
    /// Resume a fenced exact-ID removal after reopening the journal. A lost
    /// response or mismatched generation leaves the reservation charged.
    pub fn reconcile_engine_removal(
        &mut self,
        attempt: &str,
        config: &crate::mount_broker::HostEngineConfig,
    ) -> io::Result<()> {
        if !valid_name(attempt) {
            return Err(denied());
        }
        self.journal.verify_binding()?;
        self.journal.validate_records_inner(false)?;
        self.journal.verify_no_pending(attempt)?;
        match engine::read_create_request(&self.journal, &format!("request-{attempt}")) {
            Ok(request) if request.profile == Some(EngineProfile::PodmanCompat) => {
                let witness = match super::podman_init::read_witness(
                    &self.journal,
                    &format!("witness-{attempt}"),
                ) {
                    Ok(witness) => witness,
                    Err(e) if e.kind() == io::ErrorKind::NotFound => {
                        let cold = match super::podman_init::read_cold_cleanup(
                            &self.journal,
                            &format!("cold-{attempt}"),
                        ) {
                            Ok(cold) => cold,
                            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                                // An interrupted adoption may have published the ID but
                                // stopped before publishing the cold receipt. The lost
                                // create path reproves the candidate before resuming.
                                return match self.reconcile_lost_create(attempt, config)? {
                                    super::LostCreateOutcome::Adopted(_) => Ok(()),
                                    _ => Err(denied()),
                                };
                            }
                            Err(error) => return Err(error),
                        };
                        let initialized =
                            self.fence_cold_podman_removal(attempt, config.generation())?;
                        return self.reconcile_engine_removal_with(
                            attempt,
                            config.generation().as_str(),
                            |id| {
                                if cold.container != id.as_str() {
                                    return Err(denied());
                                }
                                let engine = crate::mount_broker::DockerEngine::connect(config)?;
                                engine.reconcile_cold_podman_removal(id, &cold.paths, initialized)
                            },
                        );
                    }
                    Err(e) => return Err(e),
                };
                let paths = witness.cleanup_paths.ok_or_else(denied)?;
                if request.engine != config.generation().as_str()
                    || witness.engine != request.engine
                {
                    return Err(denied());
                }
                let container =
                    engine::read_marker(&self.journal, &format!("container-{attempt}"))?;
                if container.engine != witness.engine
                    || container.container.as_deref() != Some(witness.container.as_str())
                {
                    return Err(denied());
                }
                match engine::read_marker(&self.journal, &format!("remove-{attempt}")) {
                    Err(e) if e.kind() == io::ErrorKind::NotFound => {
                        let engine = crate::mount_broker::DockerEngine::connect(config)?;
                        engine.preflight_podman()?;
                        self.fence_interrupted_podman_init(attempt, config.generation())?;
                    }
                    Err(e) => return Err(e),
                    Ok(_) => {}
                }
                return self.reconcile_engine_removal_with(
                    attempt,
                    config.generation().as_str(),
                    |id| {
                        if witness.container != id.as_str() {
                            return Err(denied());
                        }
                        let engine = crate::mount_broker::DockerEngine::connect(config)?;
                        engine.reconcile_podman_removal(id, &paths, &witness.digest)
                    },
                );
            }
            Ok(_) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
        self.reconcile_engine_removal_with(attempt, config.generation().as_str(), |id| {
            let engine = crate::mount_broker::DockerEngine::connect(config)?;
            if engine.runtime() != crate::ContainerRuntime::Docker {
                return Err(denied());
            }
            let (status, _) = engine.request(
                "DELETE",
                &format!("/v1.41/containers/{}?force=1", id.as_str()),
                None,
            )?;
            if !matches!(status, 204 | 404) || engine.inspect_exact(id)?.is_some() {
                return Err(denied());
            }
            Ok(())
        })
    }

    pub(super) fn reconcile_engine_removal_with(
        &mut self,
        attempt: &str,
        generation: &str,
        remove: impl FnOnce(&crate::mount_broker::FullContainerId) -> io::Result<()>,
    ) -> io::Result<()> {
        if !valid_name(attempt) {
            return Err(denied());
        }
        let journal = &self.journal;
        journal.verify_binding()?;
        journal.validate_records_inner(false)?;
        journal.verify_no_pending(attempt)?;
        let marker = engine::read_marker(journal, &format!("remove-{attempt}"))?;
        let container = engine::read_marker(journal, &format!("container-{attempt}"))?;
        if marker.engine != generation
            || marker.engine != container.engine
            || marker.container != container.container
        {
            return Err(denied());
        }
        let id = crate::mount_broker::FullContainerId::new(
            marker.container.as_deref().ok_or_else(denied)?,
        )?;
        remove(&id)?;
        journal.verify_binding()?;
        journal.verify_no_pending(attempt)?;
        match engine::read_marker(journal, &format!("absent-{attempt}")) {
            Ok(existing)
                if existing.engine == marker.engine && existing.container == marker.container => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                engine::write_marker(journal, "absent", &marker)?;
            }
            _ => return Err(denied()),
        }
        journal.verify_binding()
    }
    /// Publish release for a settled attempt whose stages are already absent.
    pub fn reconcile_retired(
        &mut self,
        root: &MountStageRoot,
        attempt: &str,
        session: &EngineSession,
    ) -> io::Result<()> {
        self.journal
            .reconcile(root, attempt, session.generation().as_str())
    }

    /// Retire an attempt's surviving stages after the exact engine absence
    /// record is durable. A live stage needs its original mount evidence.
    pub fn reconcile_orphan_stages(
        &mut self,
        root: &MountStageRoot,
        attempt: &str,
        session: &EngineSession,
    ) -> io::Result<()> {
        let journal = &self.journal;
        journal.reconcile_with(root, attempt, session.generation().as_str(), |names| {
            for name in names {
                match super::stage_records::read(journal, &format!("stage-{attempt}--{name}")) {
                    Ok(record) => root.retire_orphan(name, &record.into_evidence())?,
                    Err(error) if error.kind() == io::ErrorKind::NotFound => {
                        root.verify_retired(std::slice::from_ref(name))?;
                    }
                    Err(error) => return Err(error),
                }
            }
            root.verify_retired(names)
        })
    }
}

impl Journal {
    fn reconcile(&self, root: &MountStageRoot, attempt: &str, generation: &str) -> io::Result<()> {
        self.reconcile_with(root, attempt, generation, |names| {
            root.verify_retired(names)
        })
    }

    fn reconcile_with(
        &self,
        root: &MountStageRoot,
        attempt: &str,
        generation: &str,
        verify_retired: impl FnOnce(&[String]) -> io::Result<()>,
    ) -> io::Result<()> {
        if !valid_name(attempt) {
            return Err(denied());
        }
        self.verify_binding()?;
        self.validate_records_inner(false)?;
        self.verify_no_pending(attempt)?;
        let file = self.open_record(format!("lease-{attempt}").as_str())?;
        let bytes = read_record(file)?;
        let record: Record = serde_json::from_slice(&bytes).map_err(|_| denied())?;
        if record.attempt != attempt || self.paired_root(root)? != record.root {
            return Err(denied());
        }
        let marker = engine::read_marker(self, &format!("absent-{attempt}"))?;
        if marker.engine != generation {
            return Err(denied());
        }
        // A release marker is a permanent tombstone: names are never reused.
        match engine::read_marker(self, &format!("released-{attempt}")) {
            Ok(released)
                if released.engine == marker.engine && released.container == marker.container =>
            {
                return Ok(());
            }
            Ok(_) => return Err(denied()),
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
        let names: Vec<String> = record.slots.into_iter().map(|slot| slot.stage).collect();
        verify_retired(&names)?;
        self.verify_binding()?;
        if self.paired_root(root)? != record.root
            || read_record(self.open_record(format!("lease-{attempt}").as_str())?)? != bytes
        {
            return Err(denied());
        }
        engine::write_marker(self, "released", &marker)?;
        self.verify_binding()
    }
}

impl EngineIntent {
    /// Consume all path authority, retire exact live witnesses, and release only
    /// after every reserved stage is verified absent and durable.
    pub(in crate::mount_broker) fn retirement_failure(self, error: io::Error) -> RetirementFailure {
        RetirementFailure {
            error,
            stages: self.grant.into_cleanup(),
        }
    }

    pub(in crate::mount_broker) fn retire(
        mut self,
        session: &EngineSession,
    ) -> Result<(), RetirementFailure> {
        let result = (|| {
            let journal = self.grant.authority.live_journal()?;
            self.grant.authority.verify(&journal)?;
            let absent =
                engine::read_marker(&journal, &format!("absent-{}", self.grant.attempt()))?;
            if absent.engine != session.generation().as_str() || absent.engine != self.engine {
                return Err(denied());
            }
            retire_stages(&mut self.grant.stages)?;
            journal.reconcile(
                &self.grant.authority.root,
                self.grant.attempt(),
                session.generation().as_str(),
            )
        })();
        result.map_err(|error| self.retirement_failure(error))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mount_broker::custody::tests::{fixture, record, save};
    use std::fs;

    #[test]
    fn interrupted_removal_reopens_and_keeps_ambiguous_attempt_charged() {
        let directory = tempfile::tempdir().unwrap();
        let lease = record();
        let custody = fixture(directory.path(), 1);
        save(directory.path(), &lease);
        let marker = |container| engine::Marker {
            version: 1,
            attempt: lease.attempt.clone(),
            engine: "generation-1".to_owned(),
            container,
        };
        engine::write_marker(&custody.journal, "intent", &marker(None)).unwrap();
        engine::write_marker(&custody.journal, "create", &marker(None)).unwrap();
        let id = "a".repeat(64);
        engine::write_marker(&custody.journal, "container", &marker(Some(id.clone()))).unwrap();
        engine::write_marker(&custody.journal, "remove", &marker(Some(id.clone()))).unwrap();
        drop(custody);
        let mut custody = fixture(directory.path(), 1);
        assert!(
            custody
                .reconcile_engine_removal_with(&lease.attempt, "wrong", |_| panic!(
                    "wrong generation"
                ))
                .is_err()
        );
        assert!(
            custody
                .reconcile_engine_removal_with(&lease.attempt, "generation-1", |_| Err(denied()))
                .is_err()
        );
        assert!(
            engine::read_marker(&custody.journal, &format!("absent-{}", lease.attempt)).is_err()
        );
        custody
            .reconcile_engine_removal_with(&lease.attempt, "generation-1", |observed| {
                assert_eq!(observed.as_str(), id);
                Ok(())
            })
            .unwrap();
        assert!(
            engine::read_marker(&custody.journal, &format!("absent-{}", lease.attempt)).is_ok()
        );
    }

    #[test]
    fn failed_retirement_preserves_all_stage_witnesses_for_retry() {
        let directory = tempfile::tempdir().unwrap();
        let root = MountStageRoot::test_pin_synthetic(directory.path());
        for name in ["first", "second"] {
            fs::create_dir(directory.path().join(name)).unwrap();
        }
        let mut stages = vec![
            root.test_placeholder("first"),
            root.test_placeholder("second"),
        ];
        // A nonempty second slot fails removal after the first has retired.
        fs::write(directory.path().join("second/obstruction"), b"test").unwrap();
        assert!(retire_stages(&mut stages).is_err());
        let mut witnesses: Vec<_> = stages.into_iter().map(MountStage::into_rollback).collect();
        fs::remove_file(directory.path().join("second/obstruction")).unwrap();
        for witness in &mut witnesses {
            witness.retry().unwrap();
        }
        assert!(!directory.path().join("first").exists());
        assert!(!directory.path().join("second").exists());
    }

    #[test]
    fn reopen_partial_retirement_replay_and_release() {
        let journal_dir = tempfile::tempdir().unwrap();
        let stage_dir = tempfile::tempdir().unwrap();
        let root = MountStageRoot::test_pin_synthetic(stage_dir.path());
        let custody = fixture(journal_dir.path(), 1);
        let mut lease = record();
        lease.root = root.authority().unwrap();
        let mut second = record().slots.remove(0);
        second.slot = 8;
        lease.slots.push(second);
        for slot in &lease.slots {
            fs::create_dir(stage_dir.path().join(&slot.stage)).unwrap();
        }
        save(journal_dir.path(), &lease);
        let marker = |container| engine::Marker {
            version: 1,
            attempt: lease.attempt.clone(),
            engine: "generation-1".to_string(),
            container,
        };
        engine::write_marker(&custody.journal, "intent", &marker(None)).unwrap();
        engine::write_marker(&custody.journal, "create", &marker(None)).unwrap();
        let id = Some("a".repeat(64));
        engine::write_marker(&custody.journal, "container", &marker(id.clone())).unwrap();
        engine::write_marker(&custody.journal, "remove", &marker(id.clone())).unwrap();
        assert!(
            custody
                .journal
                .reconcile(&root, &lease.attempt, "generation-1")
                .is_err()
        );
        engine::write_marker(&custody.journal, "absent", &marker(id)).unwrap();
        drop(custody);
        let custody = fixture(journal_dir.path(), 1);
        assert!(
            custody
                .journal
                .reconcile(&root, &lease.attempt, "wrong-generation")
                .is_err()
        );
        fs::remove_dir(stage_dir.path().join(&lease.slots[0].stage)).unwrap();
        assert!(
            custody
                .journal
                .reconcile(&root, &lease.attempt, "generation-1")
                .is_err()
        );
        assert!(custody.journal.validate_records().is_err());
        fs::remove_dir(stage_dir.path().join(&lease.slots[1].stage)).unwrap();
        custody
            .journal
            .reconcile(&root, &lease.attempt, "generation-1")
            .unwrap();
        custody
            .journal
            .reconcile(&root, &lease.attempt, "generation-1")
            .unwrap();
        drop(custody);
        let reopened = fixture(journal_dir.path(), 1);
        assert_eq!(reopened.journal.validate_records().unwrap().len(), 3);
    }
    #[test]
    fn pending_record_quarantines_only_its_own_reconciliation() {
        use std::os::unix::fs::PermissionsExt;
        let journal_dir = tempfile::tempdir().unwrap();
        let stage_dir = tempfile::tempdir().unwrap();
        let root = MountStageRoot::test_pin_synthetic(stage_dir.path());
        let custody = fixture(journal_dir.path(), 3);
        let mut affected = record();
        affected.root = root.authority().unwrap();
        let mut independent = record();
        independent.root = affected.root;
        for lease in [&affected, &independent] {
            save(journal_dir.path(), lease);
            let marker = |container| engine::Marker {
                version: 1,
                attempt: lease.attempt.clone(),
                engine: "generation-1".to_owned(),
                container,
            };
            engine::write_marker(&custody.journal, "intent", &marker(None)).unwrap();
            engine::write_marker(&custody.journal, "create", &marker(None)).unwrap();
            let id = Some("a".repeat(64));
            for kind in ["container", "remove", "absent"] {
                engine::write_marker(&custody.journal, kind, &marker(id.clone())).unwrap();
            }
        }
        let pending = journal_dir
            .path()
            .join(format!("pending-released-{}", affected.attempt));
        fs::write(&pending, b"partial").unwrap();
        fs::set_permissions(&pending, fs::Permissions::from_mode(0o600)).unwrap();
        assert!(
            custody
                .journal
                .reconcile_with(&root, &affected.attempt, "generation-1", |_| {
                    panic!("quarantined attempt must not be released")
                })
                .is_err()
        );
        custody
            .journal
            .reconcile_with(&root, &independent.attempt, "generation-1", |_| Ok(()))
            .unwrap();
        assert!(
            !journal_dir
                .path()
                .join(format!("released-{}", affected.attempt))
                .exists()
        );
        assert!(
            journal_dir
                .path()
                .join(format!("released-{}", independent.attempt))
                .exists()
        );
    }
}
