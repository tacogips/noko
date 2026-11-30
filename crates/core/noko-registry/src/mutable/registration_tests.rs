use super::*;
use std::{cell::Cell, fs, os::unix::fs::PermissionsExt};

#[test]
fn registration_retirement_interruptions_recover_through_public_read() {
    for initial in [
        MutableRegistrationPhase::StageCopied,
        MutableRegistrationPhase::Prepared,
    ] {
        for boundary in [
            MutableRegistrationPhase::RetirementPrepared,
            MutableRegistrationPhase::RetirementRenamed,
            MutableRegistrationPhase::RetirementRemoved,
        ] {
            let temp = tempfile::tempdir().unwrap();
            let base = temp.path().canonicalize().unwrap();
            let registry_path = base.join("temporary-workflows");
            let state_path = registry_path.join(".registry-state");
            let source = base.join("candidate");
            for dir in [
                state_path.join("locks"),
                state_path.join("transactions"),
                registry_path.join("adjacent"),
                source.clone(),
                base.join("history"),
            ] {
                fs::create_dir_all(dir).unwrap();
            }
            for dir in [&state_path, &state_path.join("transactions")] {
                fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).unwrap();
            }
            fs::write(
                registry_path.join("adjacent/workflow.json"),
                br#"{"id":"adjacent"}"#,
            )
            .unwrap();
            fs::write(source.join("workflow.json"), br#"{"id":"sample"}"#).unwrap();
            fs::write(source.join("asset"), b"contents").unwrap();
            let owner = MutableRegistry::with_history_home(
                registry_path.clone(),
                base.clone(),
                base.join("history"),
            );
            assert!(
                owner
                    .register_with_hook("sample", &source, None, &|_| true, &|phase| if phase
                        == initial
                    {
                        Err(MutableError::Invalid)
                    } else {
                        Ok(())
                    })
                    .is_err()
            );
            let registry = Root::open(&registry_path, true, None).unwrap();
            let state = registry.open_dir(".registry-state").unwrap();
            let _catalog = lock(&state, "catalog.lock").unwrap();
            let activation = delete::activation(&owner, false).unwrap();
            let _origin = lock(
                &state,
                &format!("locks/{}.lock", hex(owner.origin("sample").as_bytes())),
            )
            .unwrap();
            let transactions = state.open_dir("transactions").unwrap();
            let name = transactions.names_at("").unwrap().pop().unwrap();
            let record = decode(
                &name,
                &transactions.read_file(&name, 65536).unwrap(),
                &owner,
            )
            .unwrap();
            let reached = Cell::new(false);
            assert!(
                recover(&registry, &state, &owner, &activation, &record, &|phase| {
                    if phase == boundary {
                        reached.set(true);
                        Err(MutableError::Invalid)
                    } else {
                        Ok(())
                    }
                })
                .is_err()
            );
            assert!(reached.get(), "{boundary:?}");
            assert_eq!(transactions.names_at("").unwrap().len(), 1);
            drop(_origin);
            drop(activation);
            drop(_catalog);
            drop(transactions);
            drop(state);
            drop(registry);
            assert!(owner.open("adjacent", &|_| true).is_ok());
            assert!(owner.open("adjacent", &|_| true).is_ok());
            for dir in ["transactions", "staging", "retirement"] {
                assert_eq!(fs::read_dir(state_path.join(dir)).unwrap().count(), 0);
            }
            assert!(!registry_path.join("sample").exists());
            assert_eq!(fs::read_dir(base.join("history")).unwrap().count(), 0);
        }
    }
}

#[test]
fn registration_reuses_exact_origin_capability_under_catalog_session() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let registry = base.join("temporary-workflows");
    let state = registry.join(".registry-state");
    let source = base.join("candidate");
    for dir in [
        state.join("locks"),
        state.join("transactions"),
        registry.join("adjacent"),
        source.clone(),
        base.join("history"),
    ] {
        fs::create_dir_all(dir).unwrap();
    }
    for dir in [&state, &state.join("transactions")] {
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).unwrap();
    }
    fs::write(
        registry.join("adjacent/workflow.json"),
        br#"{"id":"adjacent"}"#,
    )
    .unwrap();
    fs::write(source.join("workflow.json"), br#"{"id":"sample"}"#).unwrap();
    let owner =
        MutableRegistry::with_history_home(registry.clone(), base.clone(), base.join("history"));
    let session = owner.catalog_session().unwrap();
    let activation = session.activation_guard().unwrap();
    let origin = session.lock_origin(&activation, "sample").unwrap();
    assert!(matches!(
        owner.register_locked(
            (&session, &activation, &origin),
            "other",
            &source,
            None,
            &|_| true,
            &|_| Ok(())
        ),
        Err(MutableError::Invalid)
    ));
    assert!(matches!(
        owner.open("adjacent", &|_| true),
        Err(MutableError::WouldBlock)
    ));
    let result = owner
        .register_locked(
            (&session, &activation, &origin),
            "sample",
            &source,
            None,
            &|_| true,
            &|_| Ok(()),
        )
        .unwrap();
    assert_eq!(result.origin_id, owner.origin("sample"));
    assert!(matches!(
        owner.open("sample", &|_| true),
        Err(MutableError::WouldBlock)
    ));
    drop(origin);
    drop(activation);
    drop(session);
    assert!(owner.open("sample", &|_| true).is_ok());
}

#[test]
fn registration_raw_rename_recovery_and_history_use_fixed_clock() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let registry = base.join("temporary-workflows");
    let state = registry.join(".registry-state");
    let source = base.join("candidate");
    for dir in [
        state.join("locks"),
        state.join("transactions"),
        registry.join("adjacent"),
        source.clone(),
        base.join("history"),
    ] {
        fs::create_dir_all(dir).unwrap();
    }
    for dir in [&state, &state.join("transactions")] {
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).unwrap();
    }
    fs::write(
        registry.join("adjacent/workflow.json"),
        br#"{"id":"adjacent"}"#,
    )
    .unwrap();
    fs::write(
        source.join("workflow.json"),
        br#"{"id":"sample","loop":{"selfEvolution":{"historyRoot":"selected"}}}"#,
    )
    .unwrap();
    let instant = chrono::DateTime::parse_from_rfc3339("2024-01-02T03:04:05Z")
        .unwrap()
        .to_utc();
    let owner = MutableRegistry::with_history_home_and_clock(
        registry.clone(),
        base.clone(),
        base.join("history"),
        std::sync::Arc::new(noko_clock::FakeClock::new(instant)),
    );
    assert!(
        owner
            .register_with_hook("sample", &source, None, &|_| true, &|phase| {
                if phase == MutableRegistrationPhase::Publishing {
                    let entry = fs::read_dir(state.join("staging"))
                        .unwrap()
                        .next()
                        .unwrap()
                        .unwrap();
                    fs::rename(entry.path(), registry.join("sample")).unwrap();
                    return Err(MutableError::Invalid);
                }
                Ok(())
            })
            .is_err()
    );
    let journal = fs::read_dir(state.join("transactions"))
        .unwrap()
        .next()
        .unwrap()
        .unwrap()
        .path();
    let before = fs::read(&journal).unwrap();
    assert!(matches!(
        owner.register("../invalid", &source, None, &|_| true),
        Err(MutableError::Invalid)
    ));
    assert_eq!(fs::read(&journal).unwrap(), before);
    assert!(owner.open("adjacent", &|_| true).is_ok());
    assert!(owner.open("sample", &|_| true).is_ok());
    assert!(owner.open("sample", &|_| true).is_ok());
    assert!(!journal.exists());
    let snapshots = base.join("history/selected/sample/snapshots");
    let entries: Vec<_> = fs::read_dir(snapshots)
        .unwrap()
        .map(|e| e.unwrap().path())
        .collect();
    assert_eq!(entries.len(), 1);
    assert!(
        entries[0]
            .file_name()
            .unwrap()
            .to_str()
            .unwrap()
            .starts_with("registry-after-")
    );
    let manifest: serde_json::Value =
        serde_json::from_slice(&fs::read(entries[0].join("manifest.json")).unwrap()).unwrap();
    assert_eq!(manifest["createdAt"], "2024-01-02T03:04:05.000Z");
}

#[test]
fn registration_success_writes_one_after_snapshot_with_fixed_clock() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let registry = base.join("temporary-workflows");
    let state = registry.join(".registry-state");
    let source = base.join("candidate");
    for dir in [
        state.join("locks"),
        state.join("transactions"),
        source.clone(),
        base.join("history"),
    ] {
        fs::create_dir_all(dir).unwrap();
    }
    for dir in [&state, &state.join("transactions")] {
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).unwrap();
    }
    fs::write(
        source.join("workflow.json"),
        br#"{"id":"sample","loop":{"selfEvolution":{"historyRoot":"selected"}}}"#,
    )
    .unwrap();
    let instant = chrono::DateTime::parse_from_rfc3339("2024-01-02T03:04:05Z")
        .unwrap()
        .to_utc();
    let owner = MutableRegistry::with_history_home_and_clock(
        registry.clone(),
        base.clone(),
        base.join("history"),
        std::sync::Arc::new(noko_clock::FakeClock::new(instant)),
    );
    owner.register("sample", &source, None, &|_| true).unwrap();
    let entries: Vec<_> = fs::read_dir(base.join("history/selected/sample/snapshots"))
        .unwrap()
        .map(|e| e.unwrap().path())
        .collect();
    assert_eq!(entries.len(), 1);
    let manifest: serde_json::Value =
        serde_json::from_slice(&fs::read(entries[0].join("manifest.json")).unwrap()).unwrap();
    assert_eq!(manifest["createdAt"], "2024-01-02T03:04:05.000Z");
}
