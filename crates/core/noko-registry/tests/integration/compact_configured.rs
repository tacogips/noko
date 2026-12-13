#[cfg(unix)]
#[test]
fn authoritative_compact_refresh_cache_and_select_revalidate_closure() {
    use noko_registry::{catalog::Catalog, compact::SpecialistCatalog, mutable::MutableRegistry};
    use std::{fs, os::unix::fs::PermissionsExt};

    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let project = base.join("project");
    let home = base.join("home");
    let flow = project.join(".noko/workflows/flow");
    fs::create_dir_all(&flow).unwrap();
    fs::write(
        flow.join("workflow.json"),
        br#"{"id":"example","description":"hello world","nodes":[]}"#,
    )
    .unwrap();
    fs::write(flow.join("asset"), b"first").unwrap();
    let catalog = Catalog::new(
        project.clone(),
        home.clone(),
        MutableRegistry::new(home.join("temporary-workflows"), base),
    );
    let cards = SpecialistCatalog::refresh(&catalog, &project).unwrap();
    assert_eq!(cards.len(), 1);
    assert_eq!(cards[0].card.short_summary, "hello world");
    assert_eq!(SpecialistCatalog::list(&project).unwrap(), cards);
    let origin = &cards[0].card.origin_id;
    assert_eq!(
        SpecialistCatalog::select(&catalog, &project, "example", Some(origin)).unwrap(),
        cards[0]
    );
    fs::write(flow.join("asset"), b"other").unwrap();
    assert_eq!(SpecialistCatalog::list(&project).unwrap(), cards);
    assert!(SpecialistCatalog::select(&catalog, &project, "example", Some(origin)).is_err());
    let refreshed = SpecialistCatalog::refresh(&catalog, &project).unwrap();
    fs::set_permissions(flow.join("asset"), fs::Permissions::from_mode(0o755)).unwrap();
    assert!(
        SpecialistCatalog::select(
            &catalog,
            &project,
            "example",
            Some(&refreshed[0].card.origin_id)
        )
        .is_err()
    );
}

#[cfg(unix)]
#[test]
fn authoritative_compact_select_uses_live_precedence_across_aliases() {
    use noko_flock::LockRegistry;
    use noko_registry::{
        activation::{ActivationRecord, ActivationStore, OriginId},
        catalog::{Catalog, CatalogError, ResolveError},
        compact::{CompactStorageError, SpecialistCatalog},
        mutable::MutableRegistry,
        reglock::Held,
    };
    use std::fs;

    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let project = base.join("project");
    let home = base.join("home");
    let user_alias = home.join("workflows/user-alias");
    let project_alias = project.join(".noko/workflows/project-alias");
    fs::create_dir_all(&project).unwrap();
    fs::create_dir_all(&user_alias).unwrap();
    fs::write(
        user_alias.join("workflow.json"),
        br#"{"id":"shared","description":"user","nodes":[]}"#,
    )
    .unwrap();
    let catalog = Catalog::new(
        project.clone(),
        home.clone(),
        MutableRegistry::new(home.join("temporary-workflows"), base),
    );
    let user_card = SpecialistCatalog::refresh(&catalog, &project)
        .unwrap()
        .remove(0);

    fs::create_dir_all(&project_alias).unwrap();
    fs::write(
        project_alias.join("workflow.json"),
        br#"{"id":"shared","description":"project","nodes":[]}"#,
    )
    .unwrap();
    assert!(matches!(
        SpecialistCatalog::select(&catalog, &project, "shared", None),
        Err(CompactStorageError::StaleCard)
    ));
    assert_eq!(
        SpecialistCatalog::select(
            &catalog,
            &project,
            "shared",
            Some(&user_card.card.origin_id)
        )
        .unwrap(),
        user_card
    );

    let cards = SpecialistCatalog::refresh(&catalog, &project).unwrap();
    assert_eq!(cards.len(), 2);
    let winner = SpecialistCatalog::select(&catalog, &project, "shared", None).unwrap();
    assert_eq!(winner.workflow_name, "project-alias");

    let state = home.join("workflow-state");
    fs::create_dir(&state).unwrap();
    let activation = ActivationStore::new(state);
    let mut held = Held::new();
    held.acquire_activation(&LockRegistry::new(), &activation.lock_path())
        .unwrap();
    activation
        .set(
            &held,
            OriginId(winner.card.origin_id.clone()),
            Some(ActivationRecord {
                reason: "test".into(),
            }),
        )
        .unwrap();
    drop(held);

    assert_eq!(SpecialistCatalog::list(&project).unwrap(), cards);
    assert!(matches!(
        SpecialistCatalog::select(&catalog, &project, "shared", Some(&winner.card.origin_id)),
        Err(CompactStorageError::Registry(CatalogError::Resolve(
            ResolveError::WorkflowDeactivated
        )))
    ));
    // The active lower-ranked card must not replace the deactivated winner.
    assert!(matches!(
        SpecialistCatalog::select(&catalog, &project, "shared", None),
        Err(CompactStorageError::Registry(CatalogError::Resolve(
            ResolveError::WorkflowDeactivated
        )))
    ));
    let inactive = SpecialistCatalog::refresh(&catalog, &project).unwrap();
    assert!(
        !inactive
            .iter()
            .find(|card| card.card.origin_id == winner.card.origin_id)
            .unwrap()
            .active
    );
    let mut held = Held::new();
    held.acquire_activation(&LockRegistry::new(), &activation.lock_path())
        .unwrap();
    activation
        .set(&held, OriginId(winner.card.origin_id.clone()), None)
        .unwrap();
    drop(held);
    assert_eq!(
        SpecialistCatalog::select(&catalog, &project, "shared", Some(&winner.card.origin_id))
            .unwrap(),
        winner
    );
}

#[cfg(unix)]
#[test]
fn authoritative_compact_select_does_not_trust_cached_metadata() {
    use noko_registry::{
        catalog::Catalog,
        compact::{CompactCatalog, CompactStorageError, SpecialistCatalog},
        mutable::MutableRegistry,
    };
    use std::fs;

    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let project = base.join("project");
    let home = base.join("home");
    let flow = project.join(".noko/workflows/flow");
    fs::create_dir_all(&flow).unwrap();
    fs::write(
        flow.join("workflow.json"),
        br#"{"id":"example","nodes":[]}"#,
    )
    .unwrap();
    let catalog = Catalog::new(
        project.clone(),
        home.clone(),
        MutableRegistry::new(home.join("temporary-workflows"), base),
    );
    let cards = SpecialistCatalog::refresh(&catalog, &project).unwrap();
    let cache = project.join(".noko/specialist-catalog.json");
    let mut document: serde_json::Value =
        serde_json::from_slice(&fs::read(&cache).unwrap()).unwrap();
    document["specialists"][0]["workflowName"] = "forged-name".into();
    fs::write(&cache, serde_json::to_vec(&document).unwrap()).unwrap();
    assert_eq!(
        SpecialistCatalog::select(&catalog, &project, "example", None).unwrap(),
        cards[0]
    );
    let duplicate = document["specialists"][0].clone();
    document["specialists"]
        .as_array_mut()
        .unwrap()
        .push(duplicate);
    fs::write(&cache, serde_json::to_vec(&document).unwrap()).unwrap();
    assert!(matches!(
        SpecialistCatalog::select(&catalog, &project, "example", None),
        Err(CompactStorageError::Catalog(_))
    ));
    assert_eq!(
        CompactCatalog::load(&project)
            .unwrap()
            .page(None, None)
            .unwrap()
            .cards,
        vec![cards[0].card.clone()]
    );
}

#[cfg(unix)]
#[test]
fn authoritative_compact_refuses_unproven_winning_package() {
    use noko_registry::{
        IntegrityStatus, PackageKind, PackageManifestView, WorkflowEntry,
        catalog::{
            Catalog, CatalogError, CatalogPackage, CatalogScope, DirectSource, PackageReader,
            ResolveError,
        },
        compact::{CompactStorageError, SpecialistCatalog},
        mutable::MutableRegistry,
    };
    use std::{fs, path::PathBuf, sync::Arc};

    struct DefinitionOnlyReader;
    impl PackageReader for DefinitionOnlyReader {
        fn read_verified(
            &self,
            _package: &CatalogPackage,
            _workflow_id: &str,
        ) -> Result<Vec<u8>, CatalogError> {
            Ok(br#"{"id":"shared","nodes":[]}"#.to_vec())
        }
    }

    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let project = base.join("project");
    let home = base.join("home");
    let direct = base.join("direct");
    let package_root = base.join("package");
    fs::create_dir_all(&project).unwrap();
    for path in [&direct, &package_root.join("flow")] {
        fs::create_dir_all(path).unwrap();
        fs::write(path.join("workflow.json"), br#"{"id":"shared","nodes":[]}"#).unwrap();
    }
    let package = |integrity| CatalogPackage {
        scope: CatalogScope::Project,
        root: package_root.clone(),
        manifest: PackageManifestView {
            name: "package-alias".into(),
            version: "1".into(),
            kind: PackageKind::Workflow,
            workflows: vec![WorkflowEntry {
                id: "shared".into(),
                path: PathBuf::from("flow"),
            }],
            integrity,
            plugin_actions: vec![],
        },
    };
    let catalog = |integrity| {
        Catalog::new(
            project.clone(),
            home.clone(),
            MutableRegistry::new(home.join("temporary-workflows"), base.clone()),
        )
        .with_direct_sources(vec![DirectSource {
            scope: CatalogScope::User,
            name: "direct-alias".into(),
            directory: direct.clone(),
        }])
        .with_packages(vec![package(integrity)])
        .with_package_reader(Arc::new(DefinitionOnlyReader))
    };
    let verified = catalog(IntegrityStatus::Verified);
    assert!(SpecialistCatalog::refresh(&verified, &project).is_err());
    let direct_only = Catalog::new(
        project.clone(),
        home.clone(),
        MutableRegistry::new(home.join("temporary-workflows"), base.clone()),
    )
    .with_direct_sources(vec![DirectSource {
        scope: CatalogScope::User,
        name: "direct-alias".into(),
        directory: direct.clone(),
    }]);
    let cards = SpecialistCatalog::refresh(&direct_only, &project).unwrap();
    assert_eq!(cards.len(), 1);
    assert!(matches!(
        SpecialistCatalog::select(&verified, &project, "shared", None),
        Err(CompactStorageError::UnsupportedPackageClosure)
    ));
    assert!(matches!(
        SpecialistCatalog::select(
            &catalog(IntegrityStatus::Mismatch),
            &project,
            "shared",
            None
        ),
        Err(CompactStorageError::Registry(CatalogError::Resolve(
            ResolveError::DigestMismatch
        )))
    ));
}

#[cfg(unix)]
#[test]
fn authoritative_compact_hashes_only_the_selected_mutable_bundle() {
    use noko_registry::{
        catalog::{Catalog, CatalogSource},
        compact::{CompactStorageError, SpecialistCatalog, closure_revision},
        mutable::MutableRegistry,
    };
    use std::{fs, os::unix::fs::PermissionsExt};

    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let project = base.join("project");
    let home = base.join("home");
    let registry = home.join("temporary-workflows");
    let state = registry.join(".registry-state");
    let flow = registry.join("sample");
    fs::create_dir(&project).unwrap();
    fs::create_dir_all(state.join("transactions")).unwrap();
    for path in [&state, &state.join("transactions")] {
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    }
    fs::create_dir(&flow).unwrap();
    fs::write(
        flow.join("workflow.json"),
        br#"{"id":"sample","nodes":[{"id":"run","kind":"agent"}]}"#,
    )
    .unwrap();
    let asset = flow.join("asset");
    fs::write(&asset, b"bundle asset").unwrap();
    fs::set_permissions(&asset, fs::Permissions::from_mode(0o654)).unwrap();
    let catalog = Catalog::new(project.clone(), home, MutableRegistry::new(registry, base));
    let cards = SpecialistCatalog::refresh(&catalog, &project).unwrap();
    assert_eq!(cards.len(), 1);
    assert_eq!(cards[0].source, CatalogSource::Mutable);
    assert_eq!(cards[0].revision, closure_revision(&flow).unwrap());
    assert_eq!(
        SpecialistCatalog::select(&catalog, &project, "sample", None).unwrap(),
        cards[0]
    );

    fs::set_permissions(asset, fs::Permissions::from_mode(0o644)).unwrap();
    assert!(matches!(
        SpecialistCatalog::select(&catalog, &project, "sample", None),
        Err(CompactStorageError::StaleCard)
    ));
}

#[cfg(unix)]
#[test]
fn authoritative_compact_admits_verified_package_and_rejects_installation_drift() {
    use noko_fsafe::Root;
    use noko_registry::{
        IntegrityStatus, PackageKind, PackageManifestView, WorkflowEntry,
        catalog::{
            Catalog, CatalogError, CatalogPackage, CatalogScope, CatalogSource, DirectSource,
            PackageReader, ResolveError,
        },
        compact::{CompactStorageError, SpecialistCatalog, closure_revision},
        mutable::MutableRegistry,
    };
    use std::{
        fs,
        os::unix::fs::PermissionsExt,
        path::PathBuf,
        sync::{
            Arc, Mutex,
            atomic::{AtomicUsize, Ordering},
        },
    };

    struct FixtureReader {
        revision: String,
        alternate_root: Option<PathBuf>,
        lock: Mutex<()>,
        visits: Arc<AtomicUsize>,
    }

    impl PackageReader for FixtureReader {
        fn read_verified(
            &self,
            _package: &CatalogPackage,
            _workflow_id: &str,
        ) -> Result<Vec<u8>, CatalogError> {
            panic!("the compact catalog needs the entire installed closure");
        }

        fn with_verified_installation(
            &self,
            package: &CatalogPackage,
            workflow_id: &str,
            visit: &mut dyn FnMut(&Root) -> Result<(), CatalogError>,
        ) -> Result<(), CatalogError> {
            assert_eq!(package.manifest.name, "fixture-package");
            assert_eq!(package.manifest.version, "1");
            assert_eq!(workflow_id, "specialist");
            let _held = self.lock.lock().unwrap();
            self.visits.fetch_add(1, Ordering::Relaxed);
            let verify = || {
                let installed =
                    closure_revision(&package.root).map_err(|_| CatalogError::InvalidSource)?;
                if installed != self.revision {
                    return Err(CatalogError::Resolve(ResolveError::DigestMismatch));
                }
                Ok(())
            };
            verify()?;
            let root = self.alternate_root.as_ref().unwrap_or(&package.root);
            visit(&Root::open(root, true, None)?)?;
            verify()
        }
    }

    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let project = base.join("project");
    let home = base.join("home");
    let package_root = base.join("package");
    let shadow = base.join("shadow");
    let flow = package_root.join("workflows/specialist");
    fs::create_dir(&project).unwrap();
    fs::create_dir(&shadow).unwrap();
    fs::write(
        shadow.join("workflow.json"),
        br#"{"id":"specialist","nodes":[]}"#,
    )
    .unwrap();
    fs::create_dir_all(&flow).unwrap();
    fs::write(
        flow.join("workflow.json"),
        br#"{"id":"specialist","description":"A verified specialist","nodes":[]}"#,
    )
    .unwrap();
    let asset = flow.join("tool");
    fs::write(&asset, b"original").unwrap();
    fs::set_permissions(&asset, fs::Permissions::from_mode(0o755)).unwrap();
    let shared = package_root.join("shared");
    fs::write(&shared, b"under package lock").unwrap();

    let visits = Arc::new(AtomicUsize::new(0));
    let configured = |revision, alternate_root| {
        let registry = MutableRegistry::new(home.join("temporary-workflows"), base.clone());
        Catalog::new(project.clone(), home.clone(), registry)
            .with_direct_sources(vec![DirectSource {
                scope: CatalogScope::User,
                name: "direct-shadow".into(),
                directory: shadow.clone(),
            }])
            .with_packages(vec![CatalogPackage {
                scope: CatalogScope::Project,
                root: package_root.clone(),
                manifest: PackageManifestView {
                    name: "fixture-package".into(),
                    version: "1".into(),
                    kind: PackageKind::Workflow,
                    workflows: vec![
                        WorkflowEntry {
                            id: "specialist".into(),
                            path: PathBuf::from("workflows/specialist"),
                        },
                        WorkflowEntry {
                            id: "unavailable".into(),
                            path: PathBuf::from("workflows/missing"),
                        },
                    ],
                    integrity: IntegrityStatus::Verified,
                    plugin_actions: vec![],
                },
            }])
            .with_package_reader(Arc::new(FixtureReader {
                revision,
                alternate_root,
                lock: Mutex::new(()),
                visits: Arc::clone(&visits),
            }))
    };
    let installed = closure_revision(&package_root).unwrap();
    let catalog = configured(installed.clone(), None);
    assert!(SpecialistCatalog::refresh(&catalog, &package_root).is_err());
    assert_eq!(closure_revision(&package_root).unwrap(), installed);
    let before = visits.load(Ordering::Relaxed);
    let cards = SpecialistCatalog::refresh(&catalog, &project).unwrap();
    assert_eq!(visits.load(Ordering::Relaxed) - before, 1);
    assert_eq!(cards.len(), 2);
    assert!(SpecialistCatalog::select(&catalog, &project, "unavailable", None).is_err());
    assert_eq!(cards[0].source, CatalogSource::Package);
    assert_eq!(cards[0].card.short_summary, "A verified specialist");
    assert_eq!(cards[0].revision, closure_revision(&flow).unwrap());
    assert_eq!(
        SpecialistCatalog::select(&catalog, &project, "specialist", None).unwrap(),
        cards[0]
    );

    let wrong_installation = base.join("wrong-installation");
    fs::create_dir(&wrong_installation).unwrap();
    let invalid_root = configured(installed, Some(wrong_installation));
    assert!(matches!(
        SpecialistCatalog::select(&invalid_root, &project, "specialist", None),
        Err(CompactStorageError::Registry(CatalogError::InvalidSource))
    ));

    let assert_mismatch = || {
        assert!(matches!(
            SpecialistCatalog::select(&catalog, &project, "specialist", None),
            Err(CompactStorageError::Registry(CatalogError::Resolve(
                ResolveError::DigestMismatch
            )))
        ));
        assert_eq!(SpecialistCatalog::list(&project).unwrap(), cards);
    };

    fs::write(&asset, b"modified").unwrap();
    assert_mismatch();
    let reinstalled = configured(closure_revision(&package_root).unwrap(), None);
    assert!(matches!(
        SpecialistCatalog::select(&reinstalled, &project, "specialist", None),
        Err(CompactStorageError::StaleCard)
    ));
    fs::write(&asset, b"original").unwrap();

    fs::set_permissions(&asset, fs::Permissions::from_mode(0o644)).unwrap();
    assert_mismatch();
    fs::set_permissions(&asset, fs::Permissions::from_mode(0o755)).unwrap();

    fs::write(&shared, b"outside workflow directory").unwrap();
    assert_eq!(cards[0].revision, closure_revision(&flow).unwrap());
    assert_mismatch();

    assert!(SpecialistCatalog::refresh(&catalog, &project).is_err());
    assert_eq!(SpecialistCatalog::list(&project).unwrap(), cards);
    assert!(matches!(
        SpecialistCatalog::select(&catalog, &project, "specialist", None),
        Err(CompactStorageError::Registry(CatalogError::Resolve(
            ResolveError::DigestMismatch
        )))
    ));
}

#[cfg(unix)]
#[test]
fn compact_missing_package_preserves_observed_origin_and_unrelated_ids() {
    use noko_flock::LockRegistry;
    use noko_fsafe::Root;
    use noko_registry::{
        IntegrityStatus, PackageKind, PackageManifestView, WorkflowEntry,
        activation::{ActivationRecord, ActivationStore, OriginId},
        catalog::{
            Catalog, CatalogError, CatalogPackage, CatalogScope, CatalogSource, DirectSource,
            PackageReader, ResolveError,
        },
        compact::{CompactStorageError, SpecialistCatalog},
        mutable::MutableRegistry,
        reglock::Held,
    };
    use std::{fs, path::PathBuf, sync::Arc};

    struct KnownLocator(PathBuf);
    impl PackageReader for KnownLocator {
        fn read_verified(
            &self,
            _package: &CatalogPackage,
            _workflow_id: &str,
        ) -> Result<Vec<u8>, CatalogError> {
            panic!("historical locator cannot authorize a workflow read");
        }

        fn canonical_workflow_locator(
            &self,
            package: &CatalogPackage,
            workflow: &WorkflowEntry,
        ) -> Result<Option<PathBuf>, CatalogError> {
            assert_eq!(package.manifest.name, "package");
            assert_eq!(workflow.id, "shared");
            Ok(Some(self.0.clone()))
        }
    }

    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let project = base.join("project");
    let home = base.join("home");
    let direct = base.join("direct");
    let healthy = project.join(".noko/workflows/healthy");
    let installed = base.join("Installed");
    let actual_flow = installed.join("Flow");
    fs::create_dir_all(&actual_flow).unwrap();
    fs::create_dir_all(&healthy).unwrap();
    fs::create_dir(&direct).unwrap();
    fs::write(
        healthy.join("workflow.json"),
        br#"{"id":"healthy","nodes":[]}"#,
    )
    .unwrap();
    fs::write(
        direct.join("workflow.json"),
        br#"{"id":"shared","nodes":[]}"#,
    )
    .unwrap();
    let case_aliases = installed.join("flow").exists();
    let package = CatalogPackage {
        scope: CatalogScope::Project,
        root: if case_aliases {
            base.join("installed")
        } else {
            installed.clone()
        },
        manifest: PackageManifestView {
            name: "package".into(),
            version: "1".into(),
            kind: PackageKind::Workflow,
            workflows: vec![WorkflowEntry {
                id: "shared".into(),
                path: PathBuf::from(if case_aliases { "flow" } else { "Flow" }),
            }],
            integrity: IntegrityStatus::Verified,
            plugin_actions: vec![],
        },
    };
    let configure = || {
        Catalog::new(
            project.clone(),
            home.clone(),
            MutableRegistry::new(home.join("temporary-workflows"), base.clone()),
        )
        .with_packages(vec![package.clone()])
        .with_direct_sources(vec![DirectSource {
            scope: CatalogScope::User,
            name: "direct".into(),
            directory: direct.clone(),
        }])
    };
    let catalog = configure();
    let origin = catalog
        .list()
        .unwrap()
        .into_iter()
        .find(|entry| entry.source == CatalogSource::Package)
        .unwrap()
        .candidate
        .origin_id;
    let canonical = Root::open(&actual_flow, true, None)
        .unwrap()
        .stable_path()
        .unwrap();
    if case_aliases {
        assert_ne!(package.root.join("flow"), canonical);
    }
    fs::remove_dir(&actual_flow).unwrap();
    let cards = SpecialistCatalog::refresh(&catalog, &project).unwrap();
    assert_eq!(cards.len(), 2);
    assert!(SpecialistCatalog::select(&catalog, &project, "healthy", None).is_ok());
    assert!(matches!(
        SpecialistCatalog::select(&catalog, &project, "shared", None),
        Err(CompactStorageError::StaleCard)
    ));
    assert!(catalog.list().is_err());

    let state = home.join("workflow-state");
    fs::create_dir_all(&state).unwrap();
    let activation = ActivationStore::new(state);
    let mut held = Held::new();
    held.acquire_activation(&LockRegistry::new(), &activation.lock_path())
        .unwrap();
    activation
        .set(
            &held,
            OriginId(origin.clone()),
            Some(ActivationRecord {
                reason: "test".into(),
            }),
        )
        .unwrap();
    drop(held);

    let fresh = configure();
    for unknown in [
        &fresh,
        &configure().with_package_reader(Arc::new(KnownLocator(PathBuf::from("relative")))),
    ] {
        assert!(matches!(
            SpecialistCatalog::select(unknown, &project, "shared", None),
            Err(CompactStorageError::StaleCard)
        ));
        assert!(matches!(
            SpecialistCatalog::select(unknown, &project, "shared", Some(&origin)),
            Err(CompactStorageError::Registry(CatalogError::Resolve(
                ResolveError::InvalidOrigin
            )))
        ));
        assert!(SpecialistCatalog::select(unknown, &project, "healthy", None).is_ok());
    }
    let restored_provenance = configure().with_package_reader(Arc::new(KnownLocator(canonical)));
    for known in [&catalog, &restored_provenance] {
        assert!(matches!(
            SpecialistCatalog::select(known, &project, "shared", Some(&origin)),
            Err(CompactStorageError::Registry(CatalogError::Resolve(
                ResolveError::WorkflowDeactivated
            )))
        ));
        // The lower-ranked direct source stays shadowed by the inactive package.
        assert!(matches!(
            SpecialistCatalog::select(known, &project, "shared", None),
            Err(CompactStorageError::Registry(CatalogError::Resolve(
                ResolveError::WorkflowDeactivated
            )))
        ));
        assert!(matches!(
            SpecialistCatalog::select(known, &project, "shared", Some("unrelated")),
            Err(CompactStorageError::Registry(CatalogError::Resolve(
                ResolveError::InvalidOrigin
            )))
        ));
    }
}

#[cfg(unix)]
#[test]
fn compact_rejects_cache_inside_direct_closure() {
    use noko_registry::{
        catalog::{Catalog, CatalogScope, DirectSource},
        compact::SpecialistCatalog,
        mutable::MutableRegistry,
    };
    use std::fs;
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let flow = base.join("flow");
    let nested = flow.join("nested");
    let project = base.join("project");
    let home = base.join("home");
    fs::create_dir_all(&nested).unwrap();
    fs::create_dir(&project).unwrap();
    fs::write(flow.join("workflow.json"), br#"{"id":"direct","nodes":[]}"#).unwrap();
    let catalog = Catalog::new(
        project,
        home.clone(),
        MutableRegistry::new(home.join("temporary-workflows"), base),
    )
    .with_direct_sources(vec![DirectSource {
        scope: CatalogScope::User,
        name: "direct".into(),
        directory: flow.clone(),
    }]);
    assert!(SpecialistCatalog::refresh(&catalog, &flow).is_err());
    assert!(SpecialistCatalog::refresh(&catalog, &nested).is_err());
    assert!(!flow.join(".noko").exists());
    assert!(!nested.join(".noko").exists());
}

#[cfg(unix)]
#[test]
fn compact_refresh_rejects_a_replaced_or_reparented_cache_destination() {
    use noko_fsafe::Root;
    use noko_registry::{
        IntegrityStatus, PackageKind, PackageManifestView, WorkflowEntry,
        catalog::{Catalog, CatalogError, CatalogPackage, CatalogScope, PackageReader},
        compact::{Card, CompactCatalog, SpecialistCatalog, closure_revision},
        mutable::MutableRegistry,
    };
    use std::{
        fs,
        path::PathBuf,
        sync::{Arc, Mutex},
    };

    struct ChangeAfterCapture {
        action: Mutex<Option<Box<dyn FnOnce() + Send>>>,
        revision: String,
    }
    impl PackageReader for ChangeAfterCapture {
        fn read_verified(
            &self,
            _package: &CatalogPackage,
            _workflow_id: &str,
        ) -> Result<Vec<u8>, CatalogError> {
            panic!("refresh requires a verified installation");
        }

        fn with_verified_installation(
            &self,
            package: &CatalogPackage,
            _workflow_id: &str,
            visit: &mut dyn FnMut(&Root) -> Result<(), CatalogError>,
        ) -> Result<(), CatalogError> {
            let mut action = self.action.lock().unwrap();
            assert_eq!(closure_revision(&package.root).unwrap(), self.revision);
            visit(&Root::open(&package.root, true, None)?)?;
            // The deterministic filesystem change is made after the rooted
            // checks and capture, before the adapter returns to refresh.
            if let Some(change) = action.take() {
                change();
            }
            assert_eq!(closure_revision(&package.root).unwrap(), self.revision);
            Ok(())
        }
    }

    const CACHE: &str = "specialist-catalog.json";
    const AUTHORED: &[u8] = br#"{"id":"authored","nodes":[]}"#;
    #[derive(Clone, Copy)]
    enum Change {
        ReplaceBase,
        ReplaceParent,
        ReparentBase,
    }

    for change in [
        Change::ReplaceBase,
        Change::ReplaceParent,
        Change::ReparentBase,
    ] {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let project = base.join("project");
        let home = base.join("home");
        let working = base.join("working");
        let authored = project.join(".noko/workflows/authored");
        let package = base.join("package");
        let package_workflow = package.join("flow");
        fs::create_dir(&working).unwrap();
        fs::create_dir_all(&authored).unwrap();
        fs::create_dir_all(&package_workflow).unwrap();
        fs::write(authored.join("workflow.json"), AUTHORED).unwrap();
        fs::write(
            package_workflow.join("workflow.json"),
            br#"{"id":"packaged","nodes":[]}"#,
        )
        .unwrap();
        CompactCatalog::new(vec![Card {
            scope: "user".into(),
            origin_id: "previous".into(),
            workflow_id: "previous".into(),
            short_summary: "previous catalog".into(),
            tags: Vec::new(),
            domain: String::new(),
        }])
        .unwrap()
        .save(&working)
        .unwrap();
        let prior = fs::read(working.join(".noko").join(CACHE)).unwrap();
        let snapshot = Arc::new(Mutex::new(None));
        let displaced = match change {
            Change::ReplaceBase => base.join("displaced"),
            Change::ReplaceParent => base.join("displaced-parent"),
            Change::ReparentBase => authored.join("relocated"),
        };
        let relocate = {
            let authored = authored.clone();
            let snapshot = Arc::clone(&snapshot);
            let working = working.clone();
            let displaced = displaced.clone();
            move || {
                match change {
                    Change::ReplaceParent => {
                        fs::rename(working.join(".noko"), &displaced).unwrap();
                        fs::create_dir(working.join(".noko")).unwrap();
                    }
                    Change::ReplaceBase | Change::ReparentBase => {
                        fs::rename(&working, &displaced).unwrap();
                        fs::create_dir(&working).unwrap();
                    }
                }
                *snapshot.lock().unwrap() = Some(closure_revision(&authored).unwrap());
            }
        };
        let package_revision = closure_revision(&package).unwrap();
        let catalog = Catalog::new(
            project,
            home.clone(),
            MutableRegistry::new(home.join("temporary-workflows"), base),
        )
        .with_packages(vec![CatalogPackage {
            scope: CatalogScope::Project,
            root: package.clone(),
            manifest: PackageManifestView {
                name: "package".into(),
                version: "1".into(),
                kind: PackageKind::Workflow,
                workflows: vec![WorkflowEntry {
                    id: "packaged".into(),
                    path: PathBuf::from("flow"),
                }],
                integrity: IntegrityStatus::Verified,
                plugin_actions: vec![],
            },
        }])
        .with_package_reader(Arc::new(ChangeAfterCapture {
            action: Mutex::new(Some(Box::new(relocate))),
            revision: package_revision.clone(),
        }));
        assert!(SpecialistCatalog::refresh(&catalog, &working).is_err());
        let old_cache = if matches!(change, Change::ReplaceParent) {
            displaced.join(CACHE)
        } else {
            displaced.join(".noko").join(CACHE)
        };
        assert_eq!(fs::read(old_cache).unwrap(), prior);
        assert!(!working.join(".noko").join(CACHE).exists());
        assert_eq!(fs::read(authored.join("workflow.json")).unwrap(), AUTHORED);
        assert_eq!(
            closure_revision(&authored).unwrap(),
            snapshot.lock().unwrap().take().unwrap()
        );
        assert_eq!(closure_revision(&package).unwrap(), package_revision);
    }
}

#[cfg(unix)]
#[test]
fn compact_keeps_case_distinct_package_locators_distinct() {
    use noko_registry::{
        IntegrityStatus, PackageKind, PackageManifestView, WorkflowEntry,
        catalog::{Catalog, CatalogPackage, CatalogScope},
        mutable::MutableRegistry,
    };
    use std::{fs, path::PathBuf};

    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let project = base.join("project");
    let home = base.join("home");
    let installation = base.join("installation");
    fs::create_dir(&project).unwrap();
    fs::create_dir_all(installation.join("Flow")).unwrap();
    if installation.join("flow").exists() {
        return;
    }
    fs::create_dir(installation.join("flow")).unwrap();
    let catalog = Catalog::new(
        project,
        home.clone(),
        MutableRegistry::new(home.join("temporary-workflows"), base),
    )
    .with_packages(vec![CatalogPackage {
        scope: CatalogScope::Project,
        root: installation,
        manifest: PackageManifestView {
            name: "package".into(),
            version: "1".into(),
            kind: PackageKind::Workflow,
            workflows: ["Flow", "flow"]
                .into_iter()
                .map(|path| WorkflowEntry {
                    id: "shared".into(),
                    path: PathBuf::from(path),
                })
                .collect(),
            integrity: IntegrityStatus::Verified,
            plugin_actions: vec![],
        },
    }]);
    let entries = catalog.list().unwrap();
    assert_eq!(entries.len(), 2);
    assert_ne!(
        entries[0].candidate.origin_id,
        entries[1].candidate.origin_id
    );
}
