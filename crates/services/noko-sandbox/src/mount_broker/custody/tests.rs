use super::*;
use rustix::fs::mkfifoat;
use std::{fs, os::unix::fs::PermissionsExt, sync::mpsc, time::Duration};

mod native_lost_create;
pub(in crate::mount_broker) use native_lost_create::write_native_lost_create_request;

#[test]
fn expected_bindings_require_exact_slot_rights_and_source() {
    let open = |path| {
        openat2(
            CWD,
            path,
            OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC,
            Mode::empty(),
            ResolveFlags::NO_SYMLINKS,
        )
        .unwrap()
    };
    let first = tempfile::tempdir().unwrap();
    let second = tempfile::tempdir().unwrap();
    let source = open(first.path());
    let other = open(second.path());
    let stored = [(7, Rights::ReadOnly, stamp(&source).unwrap())];
    let binding = |slot, rights, source| StageBinding {
        slot,
        rights,
        source,
    };
    assert!(verify_bindings(&stored, &[binding(7, Rights::ReadOnly, source.as_fd())]).is_ok());
    assert!(verify_bindings(&stored, &[]).is_err());
    assert!(verify_bindings(&stored, &[binding(8, Rights::ReadOnly, source.as_fd())]).is_err());
    assert!(verify_bindings(&stored, &[binding(7, Rights::Writable, source.as_fd())]).is_err());
    assert!(verify_bindings(&stored, &[binding(7, Rights::ReadOnly, other.as_fd())]).is_err());
    let ordered = [
        (7, Rights::ReadOnly, stamp(&source).unwrap()),
        (8, Rights::Writable, stamp(&other).unwrap()),
    ];
    assert!(
        verify_bindings(
            &ordered,
            &[
                binding(7, Rights::ReadOnly, source.as_fd()),
                binding(8, Rights::Writable, other.as_fd()),
            ],
        )
        .is_ok()
    );
    assert!(
        verify_bindings(
            &ordered,
            &[
                binding(8, Rights::Writable, other.as_fd()),
                binding(7, Rights::ReadOnly, source.as_fd()),
            ],
        )
        .is_err()
    );
}

pub(super) fn fixture(path: &Path, capacity: usize) -> Custody {
    fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    let fd = directory(path).unwrap();
    flock(&fd, FlockOperation::NonBlockingLockExclusive).unwrap();
    Custody {
        journal: Arc::new(Journal {
            root: path.to_owned(),
            fd,
            capacity,
            owner_uid: rustix::process::getuid().as_raw(),
        }),
    }
}
pub(super) fn record() -> Record {
    Record {
        version: 1,
        attempt: MountStageId::new().unwrap().name().to_owned(),
        peer_uid: 123,
        peer_gid: 123,
        peer_pid: 42,
        root: (1, 2, 3),
        slots: vec![RecordSlot {
            slot: 7,
            writable: false,
            dev: 4,
            ino: 5,
            mount: 6,
            stage: MountStageId::new().unwrap().name().to_owned(),
        }],
    }
}
pub(super) fn save(root: &Path, record: &Record) {
    let path = root.join(format!("lease-{}", record.attempt));
    fs::write(&path, serde_json::to_vec(record).unwrap()).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
}

fn test_lease(custody: &Custody, stage_root: &Path) -> Lease {
    let root = MountStageRoot::test_pin_synthetic(stage_root);
    let source = openat2(
        CWD,
        stage_root,
        OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC,
        Mode::empty(),
        ResolveFlags::NO_SYMLINKS,
    )
    .unwrap();
    let admitted = stamp(&source).unwrap();
    let record = record();
    save(&custody.journal.root, &record);
    let name = format!("lease-{}", record.attempt);
    let file = custody.journal.open_record(name.as_str()).unwrap();
    Lease {
        request: ReceivedRequest {
            peer_uid: record.peer_uid,
            peer_gid: record.peer_gid,
            peer_pid: record.peer_pid,
            entries: vec![(7, Rights::ReadOnly, source, admitted)],
        },
        ids: vec![MountStageId::new().unwrap()],
        authority: StageAuthority {
            journal: Arc::downgrade(&custody.journal),
            root,
            root_stamp: record.root,
            reservation: Reservation {
                attempt: record.attempt,
                file,
                bytes: fs::read(custody.journal.root.join(name)).unwrap(),
            },
        },
    }
}

#[test]
fn owned_staging_retains_exact_descriptors_after_denial() {
    let journal = tempfile::tempdir().unwrap();
    let stage = tempfile::tempdir().unwrap();
    let custody = fixture(journal.path(), 2);
    let lease = test_lease(&custody, stage.path());
    let admitted = stamp(&lease.request.entries[0].2).unwrap();
    let failure = match lease.stage_owned() {
        Err(OwnedStageFailure::Stage { failure, bindings }) => (failure, bindings),
        _ => panic!("expected staging denial"),
    };
    assert!(failure.0.stages.is_empty());
    assert_eq!(failure.1.len(), 1);
    assert_eq!(failure.1[0].slot, 7);
    assert_eq!(failure.1[0].rights, Rights::ReadOnly);
    assert!(stamp(&failure.1[0].source).unwrap() == admitted);
    assert_eq!(custody.journal.validate_records().unwrap().len(), 2);
}

#[test]
fn submission_markers_remain_charged_and_reject_orphans_and_partial_writes() {
    let journal = tempfile::tempdir().unwrap();
    let stage = tempfile::tempdir().unwrap();
    let custody = fixture(journal.path(), 2);
    let mut lease = test_lease(&custody, stage.path());
    lease.authority.root_stamp = lease.authority.root.authority().unwrap();
    let attempt = lease.authority.reservation.attempt.clone();
    let grant = Grant {
        synthetic_paths: None,
        stages: vec![],
        bindings: vec![],
        authority: lease.authority,
        peer_uid: lease.request.peer_uid,
        peer_gid: lease.request.peer_gid,
        peer_pid: lease.request.peer_pid,
    };
    let intent = grant
        .record_typed_engine_intent(
            &crate::mount_broker::EngineGeneration::new("engine-instance-1").unwrap(),
        )
        .unwrap();
    assert_eq!(custody.journal.validate_records().unwrap().len(), 2);
    assert!(intent.record_container_id("short").is_err());
    assert!(intent.record_container_id(&"a".repeat(64)).is_err());
    intent.submit_create(&[], |_| Ok(())).unwrap();
    intent.record_container_id(&"a".repeat(64)).unwrap();
    let id = crate::mount_broker::FullContainerId::new("a".repeat(64)).unwrap();
    let wrong_id = crate::mount_broker::FullContainerId::new("b".repeat(64)).unwrap();
    let generation = crate::mount_broker::EngineGeneration::new("engine-instance-1").unwrap();
    let wrong_generation = crate::mount_broker::EngineGeneration::new("other").unwrap();
    assert!(
        intent
            .settle_absence(&wrong_id, &generation, || panic!("wrong ID submitted"))
            .is_err()
    );
    assert!(
        intent
            .settle_absence(&id, &wrong_generation, || panic!(
                "wrong generation submitted"
            ))
            .is_err()
    );

    let called = std::cell::Cell::new(false);
    assert!(
        intent
            .settle_absence(&id, &generation, || {
                called.set(true);
                Err(io::Error::other("lost reply"))
            })
            .is_err()
    );
    assert!(called.get());
    intent.settle_absence(&id, &generation, || Ok(())).unwrap();
    intent.settle_absence(&id, &generation, || Ok(())).unwrap();
    assert_eq!(custody.journal.validate_records().unwrap().len(), 2);
    assert!(intent.record_container_id(&"b".repeat(64)).is_err());
    let pending = journal.path().join(format!("pending-container-{attempt}"));
    assert!(pending.exists());
    assert!(
        intent
            .settle_absence(&id, &generation, || panic!("pending write submitted"))
            .is_err()
    );
    fs::remove_file(pending).unwrap();
    drop(intent);
    drop(custody);
    let custody = fixture(journal.path(), 1);
    assert!(custody.journal.validate_records().is_err());
    drop(custody);
    let custody = fixture(journal.path(), 2);
    fs::write(
        journal.path().join(format!("container-{attempt}")),
        b"partial",
    )
    .unwrap();
    assert!(custody.journal.validate_records().is_err());
    fs::remove_file(journal.path().join(format!("lease-{attempt}"))).unwrap();
    assert!(custody.journal.validate_records().is_err());
}

#[test]
fn cancellation_and_lost_start_reply_remain_fenced_across_reopen() {
    let journal = tempfile::tempdir().unwrap();
    let stage = tempfile::tempdir().unwrap();
    let custody = fixture(journal.path(), 3);
    let make_intent = || {
        let mut lease = test_lease(&custody, stage.path());
        lease.authority.root_stamp = lease.authority.root.authority().unwrap();
        Grant {
            synthetic_paths: None,
            stages: vec![],
            bindings: vec![],
            authority: lease.authority,
            peer_uid: lease.request.peer_uid,
            peer_gid: lease.request.peer_gid,
            peer_pid: lease.request.peer_pid,
        }
        .record_typed_engine_intent(
            &crate::mount_broker::EngineGeneration::new("engine-instance-1").unwrap(),
        )
        .unwrap()
    };
    let cancelled = make_intent();
    let id = crate::mount_broker::engine_authority::FullContainerId::new("a".repeat(64)).unwrap();
    cancelled.submit_create(&[], |_| Ok(())).unwrap();
    cancelled.record_container_id(id.as_str()).unwrap();
    cancelled.cancel().unwrap();
    cancelled.cancel().unwrap();
    assert!(
        cancelled
            .submit_start(&id, || -> io::Result<()> {
                panic!("cancelled start was submitted")
            })
            .is_err()
    );

    let delayed = make_intent();
    delayed.submit_create(&[], |_| Ok(())).unwrap();
    delayed.record_container_id(id.as_str()).unwrap();
    let (entered_tx, entered_rx) = mpsc::channel();
    let (release_tx, release_rx) = mpsc::channel();
    std::thread::scope(|scope| {
        let start_intent = &delayed;
        let start_id = &id;
        let start = scope.spawn(move || {
            start_intent.submit_start(start_id, || {
                entered_tx.send(()).unwrap();
                release_rx.recv().unwrap();
                Err::<(), _>(io::Error::other("lost reply"))
            })
        });
        entered_rx.recv().unwrap();
        let cancel = scope.spawn(|| delayed.cancel());
        release_tx.send(()).unwrap();
        assert!(start.join().unwrap().is_err());
        cancel.join().unwrap().unwrap();
    });
    assert!(
        delayed
            .submit_start(&id, || -> io::Result<()> { panic!("start replayed") })
            .is_err()
    );
    assert_eq!(custody.journal.validate_records().unwrap().len(), 4);
    drop(cancelled);
    drop(delayed);
    drop(custody);
    let reopened = fixture(journal.path(), 3);
    assert_eq!(reopened.journal.validate_records().unwrap().len(), 4);
    drop(reopened);
    assert!(
        fixture(journal.path(), 2)
            .journal
            .validate_records()
            .is_err()
    );
}

#[test]
fn create_handoff_checks_bindings_once_and_retains_uncertain_submission() {
    let journal = tempfile::tempdir().unwrap();
    let stage = tempfile::tempdir().unwrap();
    let custody = fixture(journal.path(), 2);
    let mut lease = test_lease(&custody, stage.path());
    lease.authority.root_stamp = lease.authority.root.authority().unwrap();
    let source = lease.request.entries[0].2.as_fd();
    let wrong = StageBinding {
        slot: 7,
        rights: Rights::ReadOnly,
        source,
    };
    let grant = Grant {
        synthetic_paths: None,
        stages: vec![],
        bindings: vec![],
        authority: lease.authority,
        peer_uid: lease.request.peer_uid,
        peer_gid: lease.request.peer_gid,
        peer_pid: lease.request.peer_pid,
    };
    let intent = grant
        .record_typed_engine_intent(
            &crate::mount_broker::EngineGeneration::new("engine-instance-1").unwrap(),
        )
        .unwrap();
    assert!(
        intent
            .submit_create(&[wrong], |_| -> io::Result<()> {
                panic!("invalid binding submitted")
            })
            .is_err()
    );
    assert!(
        intent
            .submit_create(&[], |paths| {
                assert!(paths.is_empty());
                intent.record_create_request(
                    br#"{"Image":"sha256:fixture","HostConfig":{"NetworkMode":"none"}}"#,
                )?;
                Err::<(), _>(io::Error::other("lost reply"))
            })
            .is_err()
    );
    assert!(
        intent
            .submit_create(&[], |_| -> io::Result<()> { panic!("create replayed") })
            .is_err()
    );
    assert_eq!(custody.journal.validate_records().unwrap().len(), 2);
    let attempt = intent.grant.attempt().to_owned();
    drop(intent);
    drop(custody);
    let reopened = fixture(journal.path(), 2);
    let request =
        engine::read_create_request(&reopened.journal, &format!("request-{attempt}")).unwrap();
    assert_eq!(request.engine, "engine-instance-1");
    assert_eq!(
        request.body,
        serde_json::json!({"Image":"sha256:fixture","HostConfig":{"NetworkMode":"none"}})
    );
    drop(reopened);
    assert!(
        fixture(journal.path(), 1)
            .journal
            .validate_records()
            .is_err()
    );
}

#[test]
fn validly_named_fifo_is_rejected_without_waiting_for_a_writer() {
    let root = tempfile::tempdir().unwrap();
    let custody = fixture(root.path(), 2);
    let name = format!("lease-{}", record().attempt);
    mkfifoat(&custody.journal.fd, name.as_str(), Mode::RUSR | Mode::WUSR).unwrap();
    let (send, receive) = mpsc::channel();
    let verifier = std::thread::spawn(move || {
        send.send(custody.journal.validate_records()).unwrap();
    });
    let result = receive.recv_timeout(Duration::from_secs(2));
    assert_eq!(
        result.unwrap().unwrap_err().kind(),
        io::ErrorKind::PermissionDenied
    );
    verifier.join().unwrap();
}

#[test]
fn live_lock_is_required_before_staging_and_is_not_transferred_to_a_reopened_journal() {
    let journal = tempfile::tempdir().unwrap();
    let stage = tempfile::tempdir().unwrap();
    let custody = fixture(journal.path(), 2);
    let lease = test_lease(&custody, stage.path());
    let in_flight = lease.authority.live_journal().unwrap();
    drop(custody);
    let separate = directory(journal.path()).unwrap();
    assert!(flock(&separate, FlockOperation::NonBlockingLockExclusive).is_err());
    drop(in_flight);
    let reopened = fixture(journal.path(), 2);
    let failure = lease.stage().err().expect("orphaned lease staged");
    assert!(failure.stages.is_empty());
    assert!(stage.path().read_dir().unwrap().next().is_none());
    assert_eq!(reopened.journal.validate_records().unwrap().len(), 2);
}

#[test]
fn reservation_bytes_and_exact_inode_must_still_be_bound() {
    let journal = tempfile::tempdir().unwrap();
    let stage = tempfile::tempdir().unwrap();
    let custody = fixture(journal.path(), 2);
    let lease = test_lease(&custody, stage.path());
    let reservation = &lease.authority.reservation;
    let path = journal
        .path()
        .join(format!("lease-{}", reservation.attempt));
    custody.journal.verify_reservation(reservation).unwrap();
    fs::write(&path, b"changed").unwrap();
    assert!(custody.journal.verify_reservation(reservation).is_err());
    fs::write(&path, &reservation.bytes).unwrap();
    custody.journal.verify_reservation(reservation).unwrap();
    fs::rename(&path, journal.path().join("original")).unwrap();
    fs::write(&path, &reservation.bytes).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
    assert!(custody.journal.verify_reservation(reservation).is_err());
    assert!(lease.stage().is_err());
    assert!(stage.path().read_dir().unwrap().next().is_none());
}
#[test]
fn durable_charge_survives_restart_and_malformed_records_block() {
    let root = tempfile::tempdir().unwrap();
    let r = record();
    {
        let journal = fixture(root.path(), 2);
        save(root.path(), &r);
        assert_eq!(journal.journal.validate_records().unwrap().len(), 2);
    }
    let journal = fixture(root.path(), 1);
    assert!(journal.journal.validate_records().is_err());
    let path = root.path().join(format!("lease-{}", r.attempt));
    fs::write(path, b"{partial").unwrap();
    assert!(journal.journal.validate_records().is_err());
}
#[test]
fn duplicate_stages_and_foreign_entries_are_rejected() {
    let root = tempfile::tempdir().unwrap();
    let journal = fixture(root.path(), 4);
    let a = record();
    let mut b = record();
    b.slots[0].stage = a.slots[0].stage.clone();
    save(root.path(), &a);
    save(root.path(), &b);
    assert!(journal.journal.validate_records().is_err());
    fs::remove_file(root.path().join(format!("lease-{}", b.attempt))).unwrap();
    fs::write(root.path().join("foreign"), b"").unwrap();
    assert!(journal.journal.validate_records().is_err());
}
#[test]
fn partial_staging_retains_prior_witness_and_stops() {
    let open_path = |path| {
        openat2(
            CWD,
            path,
            OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC,
            Mode::empty(),
            ResolveFlags::NO_SYMLINKS,
        )
        .unwrap()
    };
    let root = open_path("/");
    let other = open_path("/tmp");
    let identity = fstat(&root).unwrap().st_ino;
    let root_stamp = stamp(&root).unwrap();
    let other_stamp = stamp(&other).unwrap();
    let first = MountStageId::new().unwrap();
    let first_name = first.name().to_owned();
    let temp = tempfile::tempdir().unwrap();
    fs::create_dir(temp.path().join(&first_name)).unwrap();
    let stage_root = MountStageRoot::test_pin(temp.path());
    let second = MountStageId::new().unwrap();
    let mut calls = 0;
    let result = stage_entries(
        vec![
            (1, Rights::ReadOnly, root, root_stamp),
            (2, Rights::Writable, other, other_stamp),
        ],
        vec![first, second],
        |rights, fd, _, id| {
            calls += 1;
            if calls == 1 {
                assert_eq!(rights, Rights::ReadOnly);
                assert_eq!(fstat(fd).unwrap().st_ino, identity);
                assert_eq!(id.name(), first_name);
                let stage = stage_root.test_placeholder(id.name());
                assert_eq!(stage.path(), Some(temp.path().join(&first_name).as_path()));
                Ok(stage)
            } else {
                assert_eq!(rights, Rights::Writable);
                Err(MountStageError::Preparation(denied()))
            }
        },
    );
    let (partial, error) = result.err().expect("staging unexpectedly succeeded");
    let failure = StageFailure::from_progress(partial, error);
    let witnesses: &[MountRollback] = &failure.stages;
    assert_eq!(witnesses.len(), 1);
    assert!(temp.path().join(&first_name).is_dir());
    assert_eq!(calls, 2);
}

#[test]
fn replacement_journal_is_not_accepted() {
    let parent = tempfile::tempdir().unwrap();
    let path = parent.path().join("journal");
    let stage = parent.path().join("stage");
    fs::create_dir(&path).unwrap();
    fs::create_dir(&stage).unwrap();
    let journal = fixture(&path, 1);
    let lease = test_lease(&journal, &stage);
    let attempt = lease.authority.reservation.attempt.clone();
    fs::rename(&path, parent.path().join("original")).unwrap();
    fs::create_dir(&path).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
    assert!(journal.journal.verify_binding().is_err());
    let failure = lease.stage().err().expect("replacement journal accepted");
    assert!(failure.stages.is_empty());
    assert!(stage.read_dir().unwrap().next().is_none());
    assert!(
        parent
            .path()
            .join("original")
            .join(format!("lease-{attempt}"))
            .is_file()
    );
}

#[test]
fn grant_declines_paths_after_custody_expires_and_retains_cleanup() {
    let journal = tempfile::tempdir().unwrap();
    let stage = tempfile::tempdir().unwrap();
    let custody = fixture(journal.path(), 2);
    let lease = test_lease(&custody, stage.path());
    let name = lease.ids[0].name();
    fs::create_dir(stage.path().join(name)).unwrap();
    let staged = lease.authority.root.test_placeholder(name);
    let grant = Grant {
        synthetic_paths: None,
        stages: vec![staged],
        bindings: vec![],
        authority: lease.authority,
        peer_uid: lease.request.peer_uid,
        peer_gid: lease.request.peer_gid,
        peer_pid: lease.request.peer_pid,
    };
    drop(custody);
    assert_eq!(
        grant.stage_paths().unwrap_err().kind(),
        io::ErrorKind::PermissionDenied
    );
    assert_eq!(grant.into_cleanup().len(), 1);
}

#[test]
fn overlapping_journal_and_stage_paths_are_rejected() {
    let root = tempfile::tempdir().unwrap();
    let journal = fixture(root.path(), 2);
    let child = root.path().join("nested-stage");
    fs::create_dir(&child).unwrap();
    let stage = MountStageRoot::test_pin(&child);
    assert_eq!(
        journal.journal.paired_root(&stage).unwrap_err().kind(),
        io::ErrorKind::PermissionDenied,
    );
}

mod executor_fixture;
mod provision_fixture;

#[test]
fn interrupted_publication_is_charged_and_isolated() {
    let dir = tempfile::tempdir().unwrap();
    let custody = fixture(dir.path(), 3);
    let existing = record();
    save(dir.path(), &existing);
    let pending_attempt = record().attempt;
    let pending = dir.path().join(format!("pending-lease-{pending_attempt}"));
    fs::write(&pending, b"partial").unwrap();
    fs::set_permissions(&pending, fs::Permissions::from_mode(0o600)).unwrap();
    assert!(
        custody
            .journal
            .validate_records()
            .unwrap()
            .contains(&pending_attempt)
    );
    assert!(custody.journal.verify_no_pending(&pending_attempt).is_err());
    assert!(custody.journal.verify_no_pending(&existing.attempt).is_ok());
    drop(custody);
    let custody = fixture(dir.path(), 2);
    assert!(custody.journal.validate_records().is_err());
}

#[test]
fn publication_never_replaces_a_complete_record() {
    let dir = tempfile::tempdir().unwrap();
    let custody = fixture(dir.path(), 3);
    let name = format!("lease-{}", record().attempt);
    custody.journal.publish_record(&name, b"first").unwrap();
    assert!(custody.journal.publish_record(&name, b"second").is_err());
    assert_eq!(fs::read(dir.path().join(name)).unwrap(), b"first");
}

#[test]
fn podman_init_witness_is_scoped_one_shot_and_retains_capacity() {
    let journal = tempfile::tempdir().unwrap();
    let stage = tempfile::tempdir().unwrap();
    let custody = fixture(journal.path(), 2);
    let mut lease = test_lease(&custody, stage.path());
    lease.authority.root_stamp = lease.authority.root.authority().unwrap();
    let grant = Grant {
        synthetic_paths: None,
        stages: vec![],
        bindings: vec![],
        authority: lease.authority,
        peer_uid: lease.request.peer_uid,
        peer_gid: lease.request.peer_gid,
        peer_pid: lease.request.peer_pid,
    };
    let generation = crate::mount_broker::EngineGeneration::new("engine-instance-1").unwrap();
    let other_generation = crate::mount_broker::EngineGeneration::new("engine-instance-2").unwrap();
    let id = crate::mount_broker::FullContainerId::new("a".repeat(64)).unwrap();
    let wrong_id = crate::mount_broker::FullContainerId::new("b".repeat(64)).unwrap();
    let intent = grant.record_typed_engine_intent(&generation).unwrap();
    intent
        .submit_create(&[], |_| {
            intent.record_typed_create_request(
                CreateSpec {
                    image: "image".into(),
                    user: "123:123".into(),
                    mounts: vec![],
                    workload: None,
                },
                EngineProfile::PodmanCompat,
            )?;
            Ok(())
        })
        .unwrap();
    intent.record_container_id(id.as_str()).unwrap();
    let paths = |container: &str| {
        serde_json::from_value(serde_json::json!({
            "container_id": container, "vfs_layer": "b".repeat(64),
            "graph_identity": [1, 2], "run_identity": [3, 4],
            "identities": [[5, 6], [7, 8], [9, 10]]
        }))
        .unwrap()
    };
    assert!(
        intent
            .submit_podman_init(&id, &generation, || Ok(()))
            .is_err()
    );
    assert!(
        intent
            .record_podman_cold_cleanup(&wrong_id, &generation, || Ok(paths(wrong_id.as_str())))
            .is_err()
    );
    assert!(
        intent
            .record_podman_cold_cleanup(&id, &other_generation, || Ok(paths(id.as_str())))
            .is_err()
    );
    assert!(
        intent
            .record_podman_cold_cleanup(&id, &generation, || Ok(paths(wrong_id.as_str())))
            .is_err()
    );
    intent
        .record_podman_cold_cleanup(&id, &generation, || Ok(paths(id.as_str())))
        .unwrap();
    assert!(
        intent
            .record_podman_cold_cleanup(&id, &generation, || Ok(paths(id.as_str())))
            .is_err()
    );
    let cold_name = format!("cold-{}", intent.attempt());
    let cold = podman_init::read_cold_cleanup(&custody.journal, &cold_name).unwrap();
    assert_eq!(cold.container, id.as_str());
    assert!(podman_init::read_cold_cleanup(&custody.journal, "cold-foreign").is_err());
    assert!(custody.journal.validate_records_inner(false).is_ok());
    let cold_path = journal.path().join(&cold_name);
    let original = std::fs::read(&cold_path).unwrap();
    let mut altered: serde_json::Value = serde_json::from_slice(&original).unwrap();
    altered["engine"] = serde_json::json!("foreign-engine");
    std::fs::write(&cold_path, serde_json::to_vec(&altered).unwrap()).unwrap();
    assert!(custody.journal.validate_records_inner(false).is_err());
    assert!(
        intent
            .submit_podman_init(&id, &generation, || Ok(()))
            .is_err()
    );
    altered["engine"] = serde_json::json!(generation.as_str());
    altered["container"] = serde_json::json!(wrong_id.as_str());
    std::fs::write(&cold_path, serde_json::to_vec(&altered).unwrap()).unwrap();
    assert!(podman_init::read_cold_cleanup(&custody.journal, &cold_name).is_err());
    std::fs::write(&cold_path, original).unwrap();
    assert_eq!(
        pending_record(format!("pending-{cold_name}").as_bytes()),
        Some(("cold", intent.attempt()))
    );
    assert!(
        intent
            .submit_podman_init(&wrong_id, &generation, || Ok(()))
            .is_err()
    );
    assert!(
        intent
            .submit_podman_init(&id, &other_generation, || Ok(()))
            .is_err()
    );
    assert!(
        intent
            .submit_podman_start(&id, &generation, || Ok("c".repeat(64)), || Ok(()))
            .is_err()
    );
    assert!(
        intent
            .submit_podman_init(&id, &generation, || Err::<(), _>(io::Error::other(
                "lost reply"
            )))
            .is_err()
    );
    assert!(
        intent
            .submit_podman_init(&id, &generation, || -> io::Result<()> {
                panic!("init replayed")
            })
            .is_err()
    );
    assert!(
        intent
            .verify_podman_init(&id, &generation, || Err(io::Error::other(
                "invalid inspect"
            )))
            .is_err()
    );
    let mut changed = serde_json::to_value(paths(id.as_str())).unwrap();
    changed["vfs_layer"] = serde_json::json!("e".repeat(64));
    assert!(
        intent
            .verify_podman_init(&id, &generation, || {
                Ok(("c".repeat(64), serde_json::from_value(changed).unwrap()))
            })
            .is_err()
    );
    intent
        .verify_podman_init(&id, &generation, || {
            Ok(("c".repeat(64), paths(id.as_str())))
        })
        .unwrap();
    assert!(
        intent
            .submit_start(&id, || -> io::Result<()> { panic!("ungated start") })
            .is_err()
    );
    assert!(
        intent
            .submit_podman_start(
                &id,
                &generation,
                || Ok("d".repeat(64)),
                || -> io::Result<()> { panic!("changed spec started") }
            )
            .is_err()
    );
    intent
        .submit_podman_start(&id, &generation, || Ok("c".repeat(64)), || Ok(()))
        .unwrap();
    assert!(
        intent
            .submit_podman_start(
                &id,
                &generation,
                || -> io::Result<String> { panic!("start replayed") },
                || Ok(())
            )
            .is_err()
    );
    let attempt = intent.attempt().to_owned();
    drop(intent);
    drop(custody);
    let mut reopened = fixture(journal.path(), 2);
    reopened.journal.validate_records().unwrap();
    let config = crate::mount_broker::HostEngineConfig::new(
        "/nonexistent/podman.sock".into(),
        0,
        0,
        generation.clone(),
    )
    .unwrap();
    // A legacy witness without durable path identities must not publish a
    // removal fence or try to contact the engine on restart.
    assert!(
        reopened
            .reconcile_engine_removal(&attempt, &config)
            .is_err()
    );
    assert!(engine::read_marker(&reopened.journal, &format!("remove-{attempt}")).is_err());
    assert!(engine::read_marker(&reopened.journal, &format!("absent-{attempt}")).is_err());
    reopened
        .fence_interrupted_podman_init(&attempt, &generation)
        .unwrap();
    assert!(engine::read_marker(&reopened.journal, &format!("remove-{attempt}")).is_ok());
    drop(reopened);
    assert!(
        fixture(journal.path(), 1)
            .journal
            .validate_records()
            .is_err()
    );
}

#[test]
fn podman_witness_cleanup_paths_roundtrip_and_legacy() {
    let dir = tempfile::tempdir().unwrap();
    let custody = fixture(dir.path(), 2);
    let attempt = record().attempt;
    let id = "a".repeat(64);
    let paths = serde_json::json!({
        "container_id": id,
        "vfs_layer": "b".repeat(64),
        "graph_identity": [1, 2],
        "run_identity": [3, 4],
        "identities": [[5, 6], [7, 8], [9, 10]],
    });
    let mut witness = serde_json::json!({
        "version": 1,
        "attempt": attempt,
        "engine": "engine-instance-1",
        "container": id,
        "digest": "c".repeat(64),
        "cleanup_paths": paths,
    });
    let name = format!("witness-{attempt}");
    custody
        .journal
        .publish_record(&name, &serde_json::to_vec(&witness).unwrap())
        .unwrap();
    let restored = podman_init::read_witness(&custody.journal, &name).unwrap();
    assert_eq!(serde_json::to_value(restored).unwrap(), witness);
    witness.as_object_mut().unwrap().remove("cleanup_paths");
    let legacy: podman_init::Witness = serde_json::from_value(witness).unwrap();
    assert!(legacy.cleanup_paths.is_none());
}

pub(in crate::mount_broker) fn cold_test_intent(
    custody: &Custody,
    stage: &Path,
    generation: &crate::mount_broker::EngineGeneration,
    id: &crate::mount_broker::FullContainerId,
    image: &str,
) -> EngineIntent {
    let mut lease = test_lease(custody, stage);
    lease.authority.root_stamp = lease.authority.root.authority().unwrap();
    let grant = Grant {
        synthetic_paths: None,
        stages: vec![],
        bindings: vec![],
        authority: lease.authority,
        peer_uid: lease.request.peer_uid,
        peer_gid: lease.request.peer_gid,
        peer_pid: lease.request.peer_pid,
    };
    let intent = grant.record_typed_engine_intent(generation).unwrap();
    intent
        .submit_create(&[], |_| {
            intent.record_typed_create_request(
                CreateSpec {
                    image: image.into(),
                    user: "123:123".into(),
                    mounts: vec![],
                    workload: None,
                },
                EngineProfile::PodmanCompat,
            )
        })
        .unwrap();
    intent.record_container_id(id.as_str()).unwrap();
    intent
}

#[test]
fn cold_only_fence_requires_exact_scope_and_no_start_or_witness() {
    let journal = tempfile::tempdir().unwrap();
    let stage = tempfile::tempdir().unwrap();
    let mut custody = fixture(journal.path(), 2);
    let generation = crate::mount_broker::EngineGeneration::new("engine-instance-1").unwrap();
    let wrong = crate::mount_broker::EngineGeneration::new("engine-instance-2").unwrap();
    let id = crate::mount_broker::FullContainerId::new("a".repeat(64)).unwrap();
    let intent = cold_test_intent(&custody, stage.path(), &generation, &id, "image");
    let attempt = intent.attempt().to_owned();
    let paths = serde_json::from_value(serde_json::json!({
        "container_id": id.as_str(), "vfs_layer": "b".repeat(64),
        "graph_identity": [1, 2], "run_identity": [3, 4],
        "identities": [[5, 6], [7, 8], [9, 10]]
    }))
    .unwrap();
    assert!(
        custody
            .fence_cold_podman_removal(&attempt, &generation)
            .is_err()
    );
    intent
        .record_podman_cold_cleanup(&id, &generation, || Ok(paths))
        .unwrap();
    drop(intent);
    drop(custody);
    let mut reopened = fixture(journal.path(), 2);
    assert!(
        reopened
            .fence_cold_podman_removal(&attempt, &wrong)
            .is_err()
    );
    let witness_name = format!("witness-{attempt}");
    reopened
        .journal
        .publish_record(&witness_name, b"{}")
        .unwrap();
    assert!(
        reopened
            .fence_cold_podman_removal(&attempt, &generation)
            .is_err()
    );
    std::fs::remove_file(journal.path().join(witness_name)).unwrap();
    assert!(engine::read_marker(&reopened.journal, &format!("remove-{attempt}")).is_err());
    assert!(
        !reopened
            .fence_cold_podman_removal(&attempt, &generation)
            .unwrap()
    );
    assert!(
        !reopened
            .fence_cold_podman_removal(&attempt, &generation)
            .unwrap()
    );
    let marker = engine::read_marker(&reopened.journal, &format!("remove-{attempt}")).unwrap();
    assert_eq!(marker.container.as_deref(), Some(id.as_str()));
    engine::write_marker(&reopened.journal, "start", &marker).unwrap();
    assert!(
        reopened
            .fence_cold_podman_removal(&attempt, &generation)
            .is_err()
    );
}
