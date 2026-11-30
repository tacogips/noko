use noko_registry::{
    IntegrityStatus,
    catalog::{
        ResolveError, WorkflowCandidate, WorkflowQuery, WorkflowRank, WorkflowScope,
        resolve_workflow,
    },
};

fn candidate(
    origin: &str,
    rank: WorkflowRank,
    active: bool,
    integrity: IntegrityStatus,
) -> WorkflowCandidate {
    WorkflowCandidate {
        origin_id: origin.into(),
        workflow_name: "flow".into(),
        rank,
        active,
        integrity,
    }
}

#[test]
fn catalog_selector_respects_scope_identity_activation_and_integrity() {
    let project = candidate(
        "project",
        WorkflowRank::ProjectAuthored,
        true,
        IntegrityStatus::Verified,
    );
    let user = candidate(
        "user",
        WorkflowRank::UserAuthored,
        true,
        IntegrityStatus::Verified,
    );
    let mut query = WorkflowQuery {
        scope: WorkflowScope::Auto,
        name: "flow".into(),
        origin_id: None,
        include_deactivated: false,
    };
    assert_eq!(
        resolve_workflow(&query, &[user.clone(), project.clone()])
            .unwrap()
            .origin_id,
        "project"
    );
    query.scope = WorkflowScope::User;
    assert_eq!(
        resolve_workflow(&query, &[user.clone(), project.clone()])
            .unwrap()
            .origin_id,
        "user"
    );
    query.origin_id = Some("project".into());
    assert_eq!(
        resolve_workflow(&query, &[user.clone(), project.clone()]),
        Err(ResolveError::InvalidOrigin)
    );
    query.scope = WorkflowScope::Auto;
    query.origin_id = Some("project".into());
    let disabled = candidate(
        "project",
        WorkflowRank::ProjectAuthored,
        false,
        IntegrityStatus::Verified,
    );
    assert_eq!(
        resolve_workflow(&query, &[disabled, user.clone()]),
        Err(ResolveError::WorkflowDeactivated)
    );
    query.origin_id = None;
    let mismatch = candidate(
        "project",
        WorkflowRank::ProjectPackage,
        true,
        IntegrityStatus::Mismatch,
    );
    let shadow = candidate(
        "user",
        WorkflowRank::UserPackage,
        true,
        IntegrityStatus::Verified,
    );
    assert_eq!(
        resolve_workflow(&query, &[shadow, mismatch]),
        Err(ResolveError::DigestMismatch)
    );
}

#[cfg(unix)]
#[test]
fn configured_service_discovers_and_fetches_authored_roots_without_symlinks() {
    use noko_registry::{
        catalog::{Catalog, CatalogSource},
        mutable::MutableRegistry,
        service::RegistryService,
    };
    use std::{fs, os::unix::fs::symlink};

    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let project = base.join("project");
    let home = base.join("home");
    let project_flow = project.join(".noko/workflows/flow");
    let user_flow = home.join("workflows/flow");
    fs::create_dir_all(&project_flow).unwrap();
    fs::create_dir_all(&user_flow).unwrap();
    let project_bytes = br#"{"id":"project-flow","nodes":[]}"#;
    let user_bytes = br#"{"id":"user-flow","nodes":[]}"#;
    fs::write(project_flow.join("workflow.json"), project_bytes).unwrap();
    fs::write(user_flow.join("workflow.json"), user_bytes).unwrap();
    let registry = || MutableRegistry::new(home.join("temporary-workflows"), base.clone());
    let service = RegistryService::with_catalog(
        registry(),
        Catalog::new(project.clone(), home.clone(), registry()),
    );
    let mut query = WorkflowQuery {
        scope: WorkflowScope::Auto,
        name: "flow".into(),
        origin_id: None,
        include_deactivated: false,
    };
    let (entry, bytes) = service.fetch(&query).unwrap();
    assert_eq!(entry.workflow_id, "project-flow");
    assert_eq!(entry.source, CatalogSource::Authored);
    assert_eq!(bytes, project_bytes);
    query.scope = WorkflowScope::User;
    let (entry, bytes) = service.fetch(&query).unwrap();
    assert_eq!(entry.workflow_id, "user-flow");
    assert_eq!(bytes, user_bytes);
    query.origin_id = Some("not-an-origin".into());
    assert!(matches!(
        service.resolve(&query),
        Err(noko_registry::catalog::CatalogError::Resolve(
            ResolveError::InvalidOrigin
        ))
    ));
    query.origin_id = None;
    query.scope = WorkflowScope::Auto;
    symlink(&user_flow, project.join(".noko/workflows/link")).unwrap();
    assert!(
        matches!(
            service.resolve(&query),
            Err(noko_registry::catalog::CatalogError::Filesystem(_))
        ),
        "symlinked bundles must not be followed"
    );
}

#[cfg(unix)]
#[test]
fn configured_service_package_rank_and_mismatch_fail_closed() {
    use noko_registry::{
        PackageKind, PackageManifestView, WorkflowEntry,
        catalog::{Catalog, CatalogError, CatalogPackage, CatalogScope, PackageReader},
        mutable::MutableRegistry,
        service::RegistryService,
    };
    use std::{fs, path::PathBuf, sync::Arc};
    struct Reader;
    impl PackageReader for Reader {
        fn read_verified(
            &self,
            package: &CatalogPackage,
            id: &str,
        ) -> Result<Vec<u8>, CatalogError> {
            assert_eq!(package.scope, CatalogScope::User);
            assert_eq!(id, "package-flow");
            Ok(br#"{"id":"package-flow","nodes":[]}"#.to_vec())
        }
    }
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let project = base.join("project");
    let home = base.join("home");
    fs::create_dir_all(&project).unwrap();
    fs::create_dir_all(&home).unwrap();
    let project_package = base.join("project-package");
    let user_package = base.join("user-package");
    for path in [&project_package, &user_package] {
        fs::create_dir_all(path.join("workflow")).unwrap();
        fs::write(
            path.join("workflow/workflow.json"),
            br#"{"id":"package-flow","nodes":[]}"#,
        )
        .unwrap();
    }
    let package = |scope, root, integrity| CatalogPackage {
        scope,
        root,
        manifest: PackageManifestView {
            name: "flow".into(),
            version: "1".into(),
            kind: PackageKind::Workflow,
            workflows: vec![WorkflowEntry {
                id: "package-flow".into(),
                path: PathBuf::from("workflow"),
            }],
            integrity,
            plugin_actions: vec![],
        },
    };
    let packages = vec![
        package(CatalogScope::User, user_package, IntegrityStatus::Verified),
        package(
            CatalogScope::Project,
            project_package,
            IntegrityStatus::Mismatch,
        ),
    ];
    let registry = || MutableRegistry::new(home.join("temporary-workflows"), base.clone());
    let service = RegistryService::with_catalog(
        registry(),
        Catalog::new(project, home.clone(), registry())
            .with_packages(packages)
            .with_package_reader(Arc::new(Reader)),
    );
    let mut query = WorkflowQuery {
        scope: WorkflowScope::Auto,
        name: "flow".into(),
        origin_id: None,
        include_deactivated: false,
    };
    assert!(matches!(
        service.resolve(&query),
        Err(CatalogError::Resolve(ResolveError::DigestMismatch))
    ));
    query.scope = WorkflowScope::User;
    let selected = service.resolve(&query).unwrap();
    assert_eq!(selected.workflow_id, "package-flow");
    assert_eq!(selected.candidate.rank, WorkflowRank::UserPackage);
    let (_, bytes) = service.fetch(&query).unwrap();
    assert_eq!(bytes, br#"{"id":"package-flow","nodes":[]}"#);
}

#[cfg(unix)]
#[test]
fn configured_service_registers_fetches_and_checks_live_mutable_activation() {
    use noko_flock::LockRegistry;
    use noko_registry::{
        activation::{ActivationRecord, ActivationStore, OriginId},
        catalog::{Catalog, CatalogError, CatalogScope, CatalogSource},
        mutable::MutableRegistry,
        reglock::Held,
        service::RegistryService,
    };
    use std::{fs, os::unix::fs::PermissionsExt};
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let project = base.join("project");
    let home = base.join("home");
    let registry_dir = home.join("temporary-workflows");
    let candidate = base.join("candidate");
    for path in [
        project.clone(),
        registry_dir.join(".registry-state/locks"),
        registry_dir.join(".registry-state/transactions"),
        candidate.clone(),
        home.join("history"),
    ] {
        fs::create_dir_all(path).unwrap();
    }
    for path in [
        registry_dir.join(".registry-state"),
        registry_dir.join(".registry-state/transactions"),
    ] {
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let bytes = br#"{"id":"sample","nodes":[{"id":"run","kind":"agent"}]}"#;
    fs::write(candidate.join("workflow.json"), bytes).unwrap();
    let store = || {
        MutableRegistry::with_history_home(
            registry_dir.join("."),
            home.clone(),
            home.join("history"),
        )
    };
    let service =
        RegistryService::with_catalog(store(), Catalog::new(project, home.clone(), store()));
    let registered = service
        .register("sample", &candidate, None, &|_| true)
        .unwrap();
    let query = WorkflowQuery {
        scope: WorkflowScope::User,
        name: "sample".into(),
        origin_id: Some(registered.origin_id.clone()),
        include_deactivated: false,
    };
    let (entry, actual) = service.fetch(&query).unwrap();
    assert_eq!(actual, bytes);
    assert_eq!(entry.workflow_id, "sample");
    assert_eq!(entry.scope, CatalogScope::User);
    assert_eq!(entry.source, CatalogSource::Mutable);
    assert!(entry.mutable);
    let activation = ActivationStore::new(home.join("workflow-state"));
    let mut held = Held::new();
    held.acquire_activation(&LockRegistry::new(), &activation.lock_path())
        .unwrap();
    activation
        .set(
            &held,
            OriginId(registered.origin_id),
            Some(ActivationRecord {
                reason: "test".into(),
            }),
        )
        .unwrap();
    drop(held);
    assert!(matches!(
        service.fetch(&query),
        Err(CatalogError::Resolve(ResolveError::WorkflowDeactivated))
    ));
}

#[test]
fn configured_catalog_skips_unrelated_files_and_malformed_siblings() {
    use noko_registry::{
        catalog::{Catalog, CatalogError},
        mutable::MutableRegistry,
        service::RegistryService,
    };
    use std::fs;
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let project = base.join("project");
    let home = base.join("home");
    let workflows = project.join(".noko/workflows");
    fs::create_dir_all(workflows.join("good")).unwrap();
    fs::create_dir_all(workflows.join("broken")).unwrap();
    fs::create_dir_all(workflows.join("empty")).unwrap();
    fs::write(workflows.join("notes.txt"), b"notes").unwrap();
    fs::write(workflows.join("broken/workflow.json"), b"{").unwrap();
    fs::write(
        workflows.join("good/workflow.json"),
        br#"{"id":"valid","nodes":[]}"#,
    )
    .unwrap();
    let registry = || MutableRegistry::new(home.join("temporary-workflows"), base.clone());
    let service =
        RegistryService::with_catalog(registry(), Catalog::new(project, home.clone(), registry()));
    let mut query = WorkflowQuery {
        scope: WorkflowScope::Auto,
        name: "good".into(),
        origin_id: None,
        include_deactivated: false,
    };
    assert_eq!(service.fetch(&query).unwrap().0.workflow_id, "valid");
    query.name = "broken".into();
    query.origin_id = Some("unknown".into());
    assert!(matches!(
        service.fetch(&query),
        Err(CatalogError::Resolve(ResolveError::InvalidOrigin))
    ));
}

#[test]
fn configured_service_rejects_unrelated_mutation_registry() {
    use noko_registry::{
        catalog::{Catalog, CatalogError},
        mutable::{MutableError, MutableRegistry},
        service::RegistryService,
    };
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let home = base.join("home");
    let reader = MutableRegistry::new(home.join("temporary-workflows"), base.clone());
    let writer = MutableRegistry::new(base.join("other"), base.clone());
    let service = RegistryService::with_catalog(writer, Catalog::new(base.clone(), home, reader));
    let query = WorkflowQuery {
        scope: WorkflowScope::Auto,
        name: "flow".into(),
        origin_id: None,
        include_deactivated: false,
    };
    assert!(matches!(
        service.fetch(&query),
        Err(CatalogError::InvalidSource)
    ));
    assert!(matches!(
        service.register("flow", &base, None, &|_| true),
        Err(MutableError::Invalid)
    ));
}
