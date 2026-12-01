//! Adoption of a proven created Podman container for cold removal only.
use super::*;
use crate::mount_broker::executor::podman::candidate::{Candidate, verify_candidate};
use crate::mount_broker::podman_authority::PodmanCleanupPaths;

impl Custody {
    pub(super) fn reconcile_lost_podman(
        &mut self,
        attempt: &str,
        config: &HostEngineConfig,
        request: engine::CreateRequest,
    ) -> io::Result<LostCreateOutcome> {
        self.reconcile_lost_podman_with(
            attempt,
            config.generation().as_str(),
            request,
            |spec, nonce, name| {
                let engine = DockerEngine::connect(config)?;
                if engine.runtime() != crate::ContainerRuntime::Podman {
                    return Ok(None);
                }
                verify_candidate(&engine, spec, attempt, nonce, name)
            },
            |custody| custody.reconcile_engine_removal(attempt, config),
        )
    }

    fn reconcile_lost_podman_with(
        &mut self,
        attempt: &str,
        generation: &str,
        request: engine::CreateRequest,
        discover: impl FnOnce(&CreateSpec, &str, &str) -> io::Result<Option<Candidate>>,
        remove: impl FnOnce(&mut Custody) -> io::Result<()>,
    ) -> io::Result<LostCreateOutcome> {
        let journal = &self.journal;
        let intent = engine::read_marker(journal, &format!("intent-{attempt}"))?;
        let create = engine::read_marker(journal, &format!("create-{attempt}"))?;
        if request.version != 2
            || request.engine != generation
            || intent.engine != generation
            || create.engine != generation
        {
            return Err(denied());
        }
        let (Some(name), Some(nonce), Some(spec)) = (request.name, request.nonce, request.spec)
        else {
            return Err(denied());
        };
        for kind in ["init", "witness", "start"] {
            match journal.open_record(&format!("{kind}-{attempt}")) {
                Err(e) if e.kind() == io::ErrorKind::NotFound => {}
                _ => return Err(denied()),
            }
        }
        let existing = match engine::read_marker(journal, &format!("container-{attempt}")) {
            Ok(marker) if marker.engine == generation => Some(marker),
            Err(e) if e.kind() == io::ErrorKind::NotFound => None,
            _ => return Err(denied()),
        };
        match super::super::podman_init::read_cold_cleanup(journal, &format!("cold-{attempt}")) {
            Ok(cold) => {
                let marker = existing.ok_or_else(denied)?;
                if cold.engine != generation || marker.container.as_deref() != Some(&cold.container)
                {
                    return Err(denied());
                }
                let cancel = engine::read_marker(journal, &format!("cancel-{attempt}"))?;
                if cancel.engine != generation {
                    return Err(denied());
                }
                let id = FullContainerId::new(&cold.container)?;
                remove(self)?;
                return Ok(LostCreateOutcome::Adopted(id));
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
        for kind in ["remove", "absent", "released"] {
            match journal.open_record(&format!("{kind}-{attempt}")) {
                Err(e) if e.kind() == io::ErrorKind::NotFound => {}
                _ => return Err(denied()),
            }
        }
        let Some(candidate) = discover(&spec, &nonce, &name)? else {
            return Ok(LostCreateOutcome::Retained("candidate not proven"));
        };
        if existing
            .as_ref()
            .is_some_and(|marker| marker.container.as_deref() != Some(candidate.id.as_str()))
        {
            return Ok(LostCreateOutcome::Retained("candidate changed"));
        }
        self.publish_lost_podman(
            attempt,
            generation,
            &candidate.id,
            candidate.paths,
            existing.is_some(),
        )?;
        remove(self)?;
        Ok(LostCreateOutcome::Adopted(candidate.id))
    }

    fn publish_lost_podman(
        &self,
        attempt: &str,
        generation: &str,
        id: &FullContainerId,
        paths: PodmanCleanupPaths,
        has_container: bool,
    ) -> io::Result<()> {
        let journal = &self.journal;
        journal.verify_binding()?;
        journal.verify_no_pending(attempt)?;
        paths.validate_for_container(id.as_str())?;
        let mut marker = engine::Marker {
            version: 1,
            attempt: attempt.to_owned(),
            engine: generation.to_owned(),
            container: None,
        };
        match engine::read_marker(journal, &format!("cancel-{attempt}")) {
            Ok(existing) if existing.engine == generation => {}
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                engine::write_marker(journal, "cancel", &marker)?
            }
            _ => return Err(denied()),
        }
        marker.container = Some(id.as_str().to_owned());
        if !has_container {
            engine::write_marker(journal, "container", &marker)?;
        }
        let cold = super::super::podman_init::ColdCleanup {
            version: 1,
            attempt: attempt.to_owned(),
            engine: generation.to_owned(),
            container: id.as_str().to_owned(),
            paths,
        };
        journal.publish_record(
            &format!("cold-{attempt}"),
            &serde_json::to_vec(&cold).map_err(io::Error::other)?,
        )?;
        journal.verify_binding()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mount_broker::custody::tests::{fixture, record, save};
    use serde_json::json;
    use std::cell::Cell;

    fn paths(id: &FullContainerId) -> PodmanCleanupPaths {
        serde_json::from_value(json!({"container_id": id.as_str(), "vfs_layer": "b".repeat(64),
            "graph_identity": [1, 2], "run_identity": [3, 4], "identities": [[5, 6], [7, 8], [9, 10]]})).unwrap()
    }

    #[test]
    fn adoption_reopens_receipt_without_discovery_and_reproves_existing_marker() {
        for existing in [false, true] {
            let dir = tempfile::tempdir().unwrap();
            let lease = record();
            let custody = fixture(dir.path(), 1);
            save(dir.path(), &lease);
            let id = FullContainerId::new("a".repeat(64)).unwrap();
            let marker = engine::Marker {
                version: 1,
                attempt: lease.attempt.clone(),
                engine: "generation-1".into(),
                container: None,
            };
            for kind in ["intent", "create"] {
                engine::write_marker(&custody.journal, kind, &marker).unwrap();
            }
            let request = engine::CreateRequest {
                version: 2,
                attempt: lease.attempt.clone(),
                engine: marker.engine.clone(),
                body: Value::Null,
                profile: Some(EngineProfile::PodmanCompat),
                name: Some(format!("noko-d22-{}", "1".repeat(32))),
                nonce: Some("1".repeat(32)),
                spec: Some(CreateSpec {
                    image: format!("sha256:{}", "b".repeat(64)),
                    user: "1:1".into(),
                    mounts: vec![],
                    workload: None,
                }),
            };
            custody
                .journal
                .publish_record(
                    &format!("request-{}", lease.attempt),
                    &serde_json::to_vec(&request).unwrap(),
                )
                .unwrap();
            if existing {
                engine::write_marker(&custody.journal, "cancel", &marker).unwrap();
                engine::write_marker(
                    &custody.journal,
                    "container",
                    &engine::Marker {
                        container: Some(id.as_str().into()),
                        ..marker
                    },
                )
                .unwrap();
            }
            drop(custody);
            let mut custody = fixture(dir.path(), 1);
            let request_name = format!("request-{}", lease.attempt);
            if existing {
                let request = engine::read_create_request(&custody.journal, &request_name).unwrap();
                let wrong = FullContainerId::new("c".repeat(64)).unwrap();
                let result = custody.reconcile_lost_podman_with(
                    &lease.attempt,
                    "generation-1",
                    request,
                    |_, _, _| {
                        Ok(Some(Candidate {
                            paths: paths(&wrong),
                            id: wrong,
                        }))
                    },
                    |_| panic!("must retain"),
                );
                assert!(matches!(result.unwrap(), LostCreateOutcome::Retained(_)));
                assert!(
                    super::super::super::podman_init::read_cold_cleanup(
                        &custody.journal,
                        &format!("cold-{}", lease.attempt)
                    )
                    .is_err()
                );
            }
            let request = engine::read_create_request(&custody.journal, &request_name).unwrap();
            let result = custody.reconcile_lost_podman_with(
                &lease.attempt,
                "generation-1",
                request,
                |_, _, _| {
                    Ok(Some(Candidate {
                        paths: paths(&id),
                        id: id.clone(),
                    }))
                },
                |custody| {
                    assert!(
                        engine::read_marker(&custody.journal, &format!("cancel-{}", lease.attempt))
                            .is_ok()
                    );
                    assert_eq!(
                        engine::read_marker(
                            &custody.journal,
                            &format!("container-{}", lease.attempt)
                        )
                        .unwrap()
                        .container
                        .as_deref(),
                        Some(id.as_str())
                    );
                    assert_eq!(
                        super::super::super::podman_init::read_cold_cleanup(
                            &custody.journal,
                            &format!("cold-{}", lease.attempt)
                        )
                        .unwrap()
                        .container,
                        id.as_str()
                    );
                    Err(io::Error::other("lost removal response"))
                },
            );
            assert!(result.is_err());
            drop(custody);
            let mut custody = fixture(dir.path(), 1);
            let request = engine::read_create_request(&custody.journal, &request_name).unwrap();
            let calls = Cell::new(0);
            let result = custody
                .reconcile_lost_podman_with(
                    &lease.attempt,
                    "generation-1",
                    request,
                    |_, _, _| panic!("receipt must bypass discovery"),
                    |_| {
                        calls.set(calls.get() + 1);
                        Ok(())
                    },
                )
                .unwrap();
            assert_eq!(result, LostCreateOutcome::Adopted(id));
            assert_eq!(calls.get(), 1);
        }
    }
}
