use crate::{
    catalog::{Catalog, CatalogError, WorkflowQuery, WorkflowScope},
    mutable::{MutableError, MutableRegistry, MutableReplacePhase, PinOperation},
    service::RegistryService,
};
use noko_workflow::model::WorkflowSourcePin;
use std::{cell::Cell, fs, os::unix::fs::PermissionsExt, path::PathBuf};

const ORIGINAL: &[u8] = br#"{"id":"sample","nodes":[{"id":"run","kind":"agent"}]}"#;
const UPDATED: &[u8] = br#"{"id":"sample","nodes":[{"id":"next","kind":"agent"}]}"#;

struct Fixture {
    _temp: tempfile::TempDir,
    base: PathBuf,
    registry: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let registry = base.join("temporary-workflows");
        let state = registry.join(".registry-state");
        fs::create_dir_all(state.join("locks")).unwrap();
        fs::create_dir_all(state.join("transactions")).unwrap();
        fs::set_permissions(&state, fs::Permissions::from_mode(0o700)).unwrap();
        fs::set_permissions(
            state.join("transactions"),
            fs::Permissions::from_mode(0o700),
        )
        .unwrap();
        fs::create_dir(registry.join("sample")).unwrap();
        fs::write(registry.join("sample/workflow.json"), ORIGINAL).unwrap();
        fs::create_dir(base.join("project")).unwrap();
        fs::create_dir(base.join("history")).unwrap();
        Self {
            _temp: temp,
            base,
            registry,
        }
    }

    fn store(&self) -> MutableRegistry {
        MutableRegistry::with_history_home(
            self.registry.clone(),
            self.base.clone(),
            self.base.join("history"),
        )
    }

    fn service(&self) -> RegistryService {
        RegistryService::with_catalog(
            self.store(),
            Catalog::new(self.base.join("project"), self.base.clone(), self.store()),
        )
    }

    fn pin(&self) -> WorkflowSourcePin {
        let opened = self.store().open("sample", &|_| true).unwrap();
        WorkflowSourcePin {
            origin_id: opened.origin_id,
            mutable_registry_digest: opened.mutable_registry_digest,
            definition_revision: opened.definition_revision,
        }
    }

    fn query(&self) -> WorkflowQuery {
        WorkflowQuery {
            scope: WorkflowScope::User,
            name: "sample".into(),
            origin_id: Some(self.pin().origin_id),
            include_deactivated: false,
        }
    }

    fn operation(&self, pin: &WorkflowSourcePin) -> PinOperation {
        let hash = ring::digest::digest(&ring::digest::SHA256, UPDATED);
        let new_revision = hash.as_ref().iter().map(|b| format!("{b:02x}")).collect();
        PinOperation {
            operation_id: "operation".into(),
            owner: "owner".into(),
            session_id: "session".into(),
            execution_id: "execution".into(),
            step_id: "step".into(),
            origin_id: pin.origin_id.clone(),
            base_revision: pin.definition_revision.clone(),
            base_registry_digest: pin.mutable_registry_digest.clone(),
            request_sha256: "request".into(),
            new_revision,
        }
    }
    fn current(&self) -> Vec<u8> {
        fs::read(self.registry.join("sample/workflow.json")).unwrap()
    }
}

#[test]
fn interrupted_publication_recovers_exact_receipt() {
    for phase in [
        MutableReplacePhase::Prepared,
        MutableReplacePhase::MovingOriginal,
        MutableReplacePhase::OriginalBackedUp,
        MutableReplacePhase::PublishingReplacement,
        MutableReplacePhase::ReplacementRenamed,
        MutableReplacePhase::ReplacementPublished,
        MutableReplacePhase::ReceiptPublished,
        MutableReplacePhase::RetirementPrepared,
        MutableReplacePhase::RetirementRenamed,
        MutableReplacePhase::RetirementRemoved,
    ] {
        let f = Fixture::new();
        let pin = f.pin();
        let query = f.query();
        let op = f.operation(&pin);
        let result = f.service().update_definition_for_pin_with_receipt_hook(
            &pin,
            &op,
            &query,
            &|_| true,
            &|_| Ok(UPDATED.to_vec()),
            &|at| {
                if at == phase {
                    Err(MutableError::Invalid)
                } else {
                    Ok(())
                }
            },
        );
        assert!(result.is_err(), "{phase:?}");
        let service = f.service();
        let published = matches!(
            phase,
            MutableReplacePhase::ReplacementRenamed
                | MutableReplacePhase::ReplacementPublished
                | MutableReplacePhase::ReceiptPublished
                | MutableReplacePhase::RetirementPrepared
                | MutableReplacePhase::RetirementRenamed
                | MutableReplacePhase::RetirementRemoved
        );
        assert_eq!(
            service.pin_receipt(&op).unwrap().is_some(),
            published,
            "{phase:?}"
        );
        let calls = Cell::new(0);
        let receipt = service
            .update_definition_for_pin_with_receipt(&pin, &op, &query, &|_| true, &|_| {
                calls.set(calls.get() + 1);
                Ok(UPDATED.to_vec())
            })
            .unwrap();
        assert_eq!(calls.get(), usize::from(!published), "{phase:?}");
        assert_eq!(receipt.operation, op);
        assert_eq!(f.current(), UPDATED);
        assert_eq!(service.pin_receipt(&op).unwrap(), Some(receipt));
    }
}

#[test]
fn identical_unrelated_write_does_not_create_receipt() {
    let f = Fixture::new();
    let pin = f.pin();
    let query = f.query();
    let op = f.operation(&pin);
    let service = f.service();
    service
        .update_definition_for_origin(&query, &pin.definition_revision, &|_| true, &|_| {
            Ok(UPDATED.to_vec())
        })
        .unwrap();
    assert!(service.pin_receipt(&op).unwrap().is_none());
    assert!(
        service
            .update_definition_for_pin_with_receipt(&pin, &op, &query, &|_| true, &|_| Ok(
                UPDATED.to_vec()
            ))
            .is_err()
    );
    assert!(service.pin_receipt(&op).unwrap().is_none());
}

#[test]
fn operation_conflict_and_tampering_fail_closed() {
    let f = Fixture::new();
    let pin = f.pin();
    let query = f.query();
    let op = f.operation(&pin);
    let service = f.service();
    service
        .update_definition_for_pin_with_receipt(&pin, &op, &query, &|_| true, &|_| {
            Ok(UPDATED.to_vec())
        })
        .unwrap();
    let mut other = op.clone();
    other.execution_id = "other".into();
    assert!(matches!(
        service.pin_receipt(&other),
        Err(CatalogError::Mutable(MutableError::OperationConflict))
    ));
    let dir = f.registry.join(".registry-state/receipts");
    let file = fs::read_dir(dir).unwrap().next().unwrap().unwrap().path();
    fs::write(file, b"tampered").unwrap();
    assert!(matches!(
        service.pin_receipt(&op),
        Err(CatalogError::Mutable(MutableError::RecoveryRequired))
    ));
}

#[test]
fn missing_terminal_receipt_blocks_recovery() {
    let f = Fixture::new();
    let pin = f.pin();
    let query = f.query();
    let op = f.operation(&pin);
    assert!(
        f.service()
            .update_definition_for_pin_with_receipt_hook(
                &pin,
                &op,
                &query,
                &|_| true,
                &|_| Ok(UPDATED.to_vec()),
                &|phase| if phase == MutableReplacePhase::CleanupPublished {
                    Err(MutableError::Invalid)
                } else {
                    Ok(())
                }
            )
            .is_err()
    );
    let dir = f.registry.join(".registry-state/receipts");
    let file = fs::read_dir(dir).unwrap().next().unwrap().unwrap().path();
    fs::remove_file(file).unwrap();
    assert!(matches!(
        f.service().pin_receipt(&op),
        Err(CatalogError::Mutable(MutableError::RecoveryRequired))
    ));
}

#[test]
fn planted_receipt_blocks_restore() {
    let f = Fixture::new();
    let pin = f.pin();
    let query = f.query();
    let op = f.operation(&pin);
    assert!(
        f.service()
            .update_definition_for_pin_with_receipt_hook(
                &pin,
                &op,
                &query,
                &|_| true,
                &|_| Ok(UPDATED.to_vec()),
                &|phase| if phase == MutableReplacePhase::PublishingReplacement {
                    Err(MutableError::Invalid)
                } else {
                    Ok(())
                }
            )
            .is_err()
    );
    let other = Fixture::new();
    let other_pin = other.pin();
    let other_query = other.query();
    let mut other_op = other.operation(&other_pin);
    other_op.operation_id = op.operation_id.clone();
    other
        .service()
        .update_definition_for_pin_with_receipt(
            &other_pin,
            &other_op,
            &other_query,
            &|_| true,
            &|_| Ok(UPDATED.to_vec()),
        )
        .unwrap();
    let from = other.registry.join(".registry-state/receipts");
    let file = fs::read_dir(from).unwrap().next().unwrap().unwrap().path();
    fs::copy(
        &file,
        f.registry
            .join(".registry-state/receipts")
            .join(file.file_name().unwrap()),
    )
    .unwrap();
    assert!(matches!(
        f.service().pin_receipt(&op),
        Err(CatalogError::Mutable(MutableError::RecoveryRequired))
    ));
}

#[test]
fn receipt_does_not_change_registry_digest() {
    let f = Fixture::new();
    let pin = f.pin();
    let query = f.query();
    let op = f.operation(&pin);
    let service = f.service();
    service
        .update_definition_for_pin_with_receipt(&pin, &op, &query, &|_| true, &|_| {
            Ok(UPDATED.to_vec())
        })
        .unwrap();
    let before = f.pin().mutable_registry_digest;
    service.retire_pin_receipt(&op).unwrap();
    assert_eq!(f.pin().mutable_registry_digest, before);
}

#[test]
fn fence_denial_discards_prepared_transaction() {
    let f = Fixture::new();
    let pin = f.pin();
    let query = f.query();
    let op = f.operation(&pin);
    let calls = Cell::new(0);
    let prepared = Cell::new(false);
    let result = f.service().update_definition_for_pin_with_receipt_hooks(
        &pin,
        &op,
        &query,
        &|_| true,
        &|_| Ok(UPDATED.to_vec()),
        &|id, operation| {
            assert!(prepared.get());
            assert!(!id.is_empty());
            assert_eq!(operation, &op);
            calls.set(calls.get() + 1);
            Err(MutableError::Invalid)
        },
        &|phase| {
            assert_ne!(phase, MutableReplacePhase::MovingOriginal);
            if phase == MutableReplacePhase::Prepared {
                prepared.set(true);
            }
            Ok(())
        },
    );
    assert!(matches!(
        result,
        Err(CatalogError::Mutable(MutableError::OperationConflict))
    ));
    assert_eq!(calls.get(), 1);
    assert_eq!(f.current(), ORIGINAL);
    assert_eq!(f.pin().mutable_registry_digest, pin.mutable_registry_digest);
    assert!(f.service().pin_receipt(&op).unwrap().is_none());
    assert_eq!(
        fs::read_dir(f.registry.join(".registry-state/transactions"))
            .unwrap()
            .count(),
        0
    );
}

#[test]
fn fence_identifies_receipt_and_is_skipped_on_replay() {
    let f = Fixture::new();
    let pin = f.pin();
    let query = f.query();
    let op = f.operation(&pin);
    let captured = std::cell::RefCell::new(String::new());
    let service = f.service();
    let receipt = service
        .update_definition_for_pin_with_receipt_fenced(
            &pin,
            &op,
            &query,
            &|_| true,
            &|_| Ok(UPDATED.to_vec()),
            &|id, operation| {
                assert_eq!(operation, &op);
                captured.replace(id.to_owned());
                Ok(())
            },
        )
        .unwrap();
    assert_eq!(*captured.borrow(), receipt.transaction_id);
    let replay = service
        .update_definition_for_pin_with_receipt_fenced(
            &pin,
            &op,
            &query,
            &|_| true,
            &|_| panic!("replay check"),
            &|_, _| panic!("replay fence"),
        )
        .unwrap();
    assert_eq!(replay, receipt);
}

#[test]
fn fenced_crashes_recover_according_to_publication_boundary() {
    for phase in [
        MutableReplacePhase::MovingOriginal,
        MutableReplacePhase::OriginalBackedUp,
        MutableReplacePhase::PublishingReplacement,
        MutableReplacePhase::ReplacementRenamed,
        MutableReplacePhase::ReplacementPublished,
    ] {
        let f = Fixture::new();
        let pin = f.pin();
        let query = f.query();
        let op = f.operation(&pin);
        let id = std::cell::RefCell::new(String::new());
        let fenced = Cell::new(false);
        let result = f.service().update_definition_for_pin_with_receipt_hooks(
            &pin,
            &op,
            &query,
            &|_| true,
            &|_| Ok(UPDATED.to_vec()),
            &|tx, operation| {
                assert_eq!(operation, &op);
                assert!(!fenced.replace(true));
                id.replace(tx.to_owned());
                Ok(())
            },
            &|at| {
                if at == phase {
                    assert!(fenced.get());
                    Err(MutableError::Invalid)
                } else {
                    Ok(())
                }
            },
        );
        assert!(result.is_err());
        let receipt = f.service().pin_receipt(&op).unwrap();
        let published = matches!(
            phase,
            MutableReplacePhase::ReplacementRenamed | MutableReplacePhase::ReplacementPublished
        );
        assert_eq!(receipt.is_some(), published, "{phase:?}");
        if let Some(receipt) = receipt {
            assert_eq!(receipt.transaction_id, *id.borrow());
        }
        assert_eq!(f.current(), if published { UPDATED } else { ORIGINAL });
    }
}
