#![cfg(unix)]

use noko_registry::{
    catalog::{Catalog, CatalogError, WorkflowQuery, WorkflowScope},
    mutable::{MutableError, MutableRegistry},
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

    fn current(&self) -> Vec<u8> {
        fs::read(self.registry.join("sample/workflow.json")).unwrap()
    }
}

#[test]
fn pinned_update_validates_the_admitted_document_and_publishes() {
    let f = Fixture::new();
    let pin = f.pin();
    let called = Cell::new(false);
    let revision = f
        .service()
        .update_definition_for_pin(&pin, &f.query(), &|_| true, &|document| {
            called.set(true);
            assert_eq!(
                document.authored_files["workflow.json"].as_bytes(),
                ORIGINAL
            );
            Ok(UPDATED.to_vec())
        })
        .unwrap();
    assert!(called.get());
    assert_ne!(revision, pin.definition_revision);
    assert_eq!(f.current(), UPDATED);
}

#[test]
fn pinned_update_rejects_wrong_pin_and_origin_before_transform() {
    let f = Fixture::new();
    let pin = f.pin();
    for altered in [
        WorkflowSourcePin {
            definition_revision: "wrong".into(),
            ..pin.clone()
        },
        WorkflowSourcePin {
            mutable_registry_digest: "wrong".into(),
            ..pin.clone()
        },
        WorkflowSourcePin {
            origin_id: "wrong".into(),
            ..pin.clone()
        },
    ] {
        let called = Cell::new(false);
        let result =
            f.service()
                .update_definition_for_pin(&altered, &f.query(), &|_| true, &|_| {
                    called.set(true);
                    Ok(UPDATED.to_vec())
                });
        assert!(matches!(
            result,
            Err(CatalogError::Mutable(
                MutableError::RevisionChangedBeforeLaunch
            ))
        ));
        assert!(!called.get());
        assert_eq!(f.current(), ORIGINAL);
    }
}

#[test]
fn pinned_update_rejects_unrelated_drift_without_transform() {
    let f = Fixture::new();
    let pin = f.pin();
    fs::create_dir(f.registry.join("other")).unwrap();
    fs::write(f.registry.join("other/workflow.json"), br#"{"id":"other"}"#).unwrap();
    let called = Cell::new(false);
    let result = f
        .service()
        .update_definition_for_pin(&pin, &f.query(), &|_| true, &|_| {
            called.set(true);
            Ok(UPDATED.to_vec())
        });
    assert!(matches!(
        result,
        Err(CatalogError::Mutable(
            MutableError::RevisionChangedBeforeLaunch
        ))
    ));
    assert!(!called.get());
    assert_eq!(f.current(), ORIGINAL);
}

#[test]
fn pinned_update_rejects_invalid_transform_without_publication() {
    let f = Fixture::new();
    let pin = f.pin();
    let result = f
        .service()
        .update_definition_for_pin(&pin, &f.query(), &|_| true, &|_| Ok(b"invalid".to_vec()));
    assert!(result.is_err());
    assert_eq!(f.current(), ORIGINAL);
}

#[test]
fn equal_replacement_does_not_credit_a_stale_operation() {
    let f = Fixture::new();
    let pin = f.pin();
    let service = f.service();
    service
        .update_definition_for_origin(&f.query(), &pin.definition_revision, &|_| true, &|_| {
            Ok(UPDATED.to_vec())
        })
        .unwrap();
    let called = Cell::new(false);
    let result = service.update_definition_for_pin(&pin, &f.query(), &|_| true, &|_| {
        called.set(true);
        Ok(UPDATED.to_vec())
    });
    assert!(matches!(
        result,
        Err(CatalogError::Mutable(
            MutableError::RevisionChangedBeforeLaunch
        ))
    ));
    assert!(!called.get());
    assert_eq!(f.current(), UPDATED);
}
