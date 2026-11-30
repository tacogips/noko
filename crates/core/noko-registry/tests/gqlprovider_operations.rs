#![cfg(unix)]

use noko_fsafe::{FileKind, Root};
use noko_redact::Redactor;
use noko_registry::{
    IntegrityStatus, PackageKind, PackageManifestView, WorkflowEntry,
    activation::ActivationRecord,
    catalog::{Catalog, CatalogPackage, CatalogScope, WorkflowQuery, WorkflowScope},
    coordinator::consolidate::{DeactivateConsolidation, DeleteConsolidation},
    gqlprovider::{
        GraphqlRegistryProvider, ProviderError, RegistryConsolidation, RegistryFilter,
        RegistryProvenance, RegistrySourceKind, WebRegistryProvider,
    },
    mutable::{MutableRegistration, MutableRegistry},
    service::RegistryService,
};
use serde_json::json;
use std::{fs, os::unix::fs::PermissionsExt, path::PathBuf};

const INLINE: &[u8] =
    br#"{"id":"sample","description":"safe  edit","nodes":[{"id":"run","kind":"agent","prompt":"opaque input"}]}"#;

struct Fixture {
    _temp: tempfile::TempDir,
    base: PathBuf,
    root: PathBuf,
    history: PathBuf,
    service: RegistryService,
}

impl Fixture {
    fn new() -> Self {
        Self::with_unavailable_package(true)
    }

    fn with_unavailable_package(include: bool) -> Self {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let root = base.join("temporary-workflows");
        let state = root.join(".registry-state");
        let project = base.join("project");
        let history = base.join("history");
        let project_source = project.join(".noko/workflows/private");
        for directory in [
            state.join("locks"),
            state.join("transactions"),
            history.clone(),
            project_source.clone(),
        ] {
            fs::create_dir_all(directory).unwrap();
        }
        for directory in [state.clone(), state.join("transactions")] {
            fs::set_permissions(directory, fs::Permissions::from_mode(0o700)).unwrap();
        }
        fs::write(
            project_source.join("workflow.json"),
            br#"{"id":"private","nodes":[{"id":"run","kind":"agent"}]}"#,
        )
        .unwrap();
        let owner = MutableRegistry::with_history_home(root.clone(), base.clone(), history.clone());
        // An unavailable unrelated package cannot affect the user-mutable provider.
        let mut catalog = Catalog::new(project, base.clone(), owner.clone());
        if include {
            catalog = catalog.with_packages(vec![CatalogPackage {
                scope: CatalogScope::User,
                root: base.join("unavailable-package"),
                manifest: PackageManifestView {
                    name: "unrelated".into(),
                    version: "1".into(),
                    kind: PackageKind::Workflow,
                    workflows: vec![WorkflowEntry {
                        id: "unrelated".into(),
                        path: PathBuf::from("flow"),
                    }],
                    integrity: IntegrityStatus::Verified,
                    plugin_actions: vec![],
                },
            }]);
        }
        Self {
            _temp: temp,
            base,
            root,
            history,
            service: RegistryService::with_catalog(owner, catalog),
        }
    }

    fn web<'a>(&'a self, redactor: &'a Redactor) -> WebRegistryProvider<'a> {
        WebRegistryProvider::new(&self.service, "web", b"test key", redactor, false).unwrap()
    }

    fn history(&self) -> Vec<(String, FileKind, Vec<u8>)> {
        let root = Root::open(&self.history, true, None).unwrap();
        root.inventory()
            .unwrap()
            .into_iter()
            .map(|entry| {
                let bytes = if entry.info.kind == FileKind::Regular {
                    root.read_file(&entry.path, 8 * 1024 * 1024).unwrap()
                } else {
                    Vec::new()
                };
                (entry.path, entry.info.kind, bytes)
            })
            .collect()
    }

    fn active_bytes(&self) -> Vec<u8> {
        fs::read(self.base.join("workflow-state/activation.json")).unwrap()
    }
}

fn query(result: &MutableRegistration) -> WorkflowQuery {
    WorkflowQuery {
        scope: WorkflowScope::User,
        name: result.workflow_id.as_str().into(),
        origin_id: Some(result.origin_id.clone()),
        include_deactivated: false,
    }
}

#[test]
fn web_registration_listing_read_and_consolidation_use_public_policy() {
    let fixture = Fixture::new();
    let redactor = Redactor::new();
    let provider = fixture.web(&redactor);
    assert!(
        provider
            .workflows(&RegistryFilter::default())
            .unwrap()
            .is_empty()
    );
    for invalid in [
        RegistryFilter {
            scope: Some(WorkflowScope::Project),
            ..RegistryFilter::default()
        },
        RegistryFilter {
            source_kind: Some(RegistrySourceKind::Package),
            ..RegistryFilter::default()
        },
        RegistryFilter {
            provenance: Some(RegistryProvenance::Immutable),
            ..RegistryFilter::default()
        },
        RegistryFilter {
            mutable: Some(false),
            ..RegistryFilter::default()
        },
    ] {
        assert!(matches!(
            provider.workflows(&invalid),
            Err(ProviderError::Invalid)
        ));
    }
    let registered = provider.register(INLINE, None, &|_| true).unwrap();
    let target = query(&registered);
    let listed = provider
        .workflows(&RegistryFilter {
            query: Some("SAMPLE".into()),
            description: Some("safe edit".into()),
            scope: Some(WorkflowScope::User),
            active: Some(true),
            ..RegistryFilter::default()
        })
        .unwrap();
    assert_eq!(listed.len(), 1);
    assert_eq!(listed[0].entry.candidate.origin_id, registered.origin_id);
    assert_eq!(listed[0].description.as_deref(), Some("safe edit"));
    let fetched = provider.workflow(&target).unwrap();
    assert_eq!(fetched.revision, registered.definition_revision);
    assert_eq!(fetched.definition["id"], "sample");
    assert_eq!(fetched.definition["description"], "safe edit");
    assert!(fetched.definition["nodes"][0]["prompt"]["$nokoRetain"].is_string());

    let history_before = fixture.history();
    for invalid in [
        br#"{"id":"handle","nodes":[{"id":"n","kind":"agent","prompt":{"$nokoRetain":"forged"}}]}"#
            .as_slice(),
        br#"{"id":"external","nodes":[{"id":"n","nodeFile":"../outside.json"}]}"#,
        br#"{"id":"absolute","nodes":[{"id":"n","nodeFile":"/outside.json"}]}"#,
    ] {
        assert!(provider.register(invalid, None, &|_| true).is_err());
    }
    assert!(
        provider
            .register(&vec![b'x'; 512 * 1024 + 1], None, &|_| true)
            .is_err()
    );
    assert!(matches!(
        provider.register(INLINE, None, &|_| true),
        Err(ProviderError::Conflict)
    ));
    assert_eq!(fixture.history(), history_before);
    assert_eq!(
        fs::read(fixture.root.join("sample/workflow.json")).unwrap(),
        INLINE
    );

    let mut wrong = target.clone();
    wrong.origin_id = None;
    assert!(matches!(
        provider.workflow(&wrong),
        Err(ProviderError::Invalid)
    ));
    assert!(provider.consolidate().is_err());
    assert_eq!(fixture.history(), history_before);
}

#[test]
fn web_denies_both_native_admissible_consolidation_modes_without_mutation() {
    const SECOND: &[u8] = br#"{"id":"second","nodes":[{"id":"another","kind":"agent"}]}"#;
    const REPLACEMENT: &[u8] =
        br#"{"id":"replacement","nodes":[{"id":"replacement-node","kind":"agent"}]}"#;

    for deleting in [false, true] {
        let fixture = Fixture::with_unavailable_package(false);
        let redactor = Redactor::new();
        let provider = fixture.web(&redactor);
        let first = provider.register(INLINE, None, &|_| true).unwrap();
        let second = provider
            .register(
                SECOND,
                Some(ActivationRecord {
                    reason: "prior hold".into(),
                }),
                &|_| true,
            )
            .unwrap();
        let mut second_source = query(&second);
        second_source.include_deactivated = true;
        let sources = [query(&first), second_source];
        assert_ne!(sources[0].origin_id, sources[1].origin_id);
        assert_eq!(fixture.service.fetch(&sources[0]).unwrap().1, INLINE);
        assert_eq!(fixture.service.fetch(&sources[1]).unwrap().1, SECOND);

        let replacement = fixture.base.join("candidate");
        fs::create_dir(&replacement).unwrap();
        fs::write(replacement.join("workflow.json"), REPLACEMENT).unwrap();
        let request = || {
            if deleting {
                RegistryConsolidation::Delete(DeleteConsolidation {
                    sources: &sources,
                    replacement_id: "replacement",
                    replacement: &replacement,
                    replacement_activation: None,
                })
            } else {
                RegistryConsolidation::Deactivate(DeactivateConsolidation {
                    sources: &sources,
                    replacement_id: "replacement",
                    replacement: &replacement,
                    replacement_activation: None,
                    source_deactivation: ActivationRecord {
                        reason: "native retirement".into(),
                    },
                })
            }
        };

        let history_root = Root::open(&fixture.history, true, None).unwrap();
        let history_inventory = history_root.inventory().unwrap();
        let history_before = fixture.history();
        assert!(!history_before.is_empty());
        let activation_before = fixture.active_bytes();
        assert!(matches!(
            provider.consolidate_workflows(request()),
            Err(ProviderError::Invalid)
        ));
        for (name, original) in [("sample", INLINE), ("second", SECOND)] {
            assert_eq!(
                fs::read(fixture.root.join(name).join("workflow.json")).unwrap(),
                original
            );
        }
        assert_eq!(fixture.active_bytes(), activation_before);
        assert_eq!(fixture.history(), history_before);
        assert_eq!(history_root.inventory().unwrap(), history_inventory);
        assert!(!fixture.root.join("replacement").exists());
        assert!(
            !fixture
                .root
                .join(".registry-state/consolidation/pending.json")
                .exists()
        );
        assert_eq!(
            fs::read(replacement.join("workflow.json")).unwrap(),
            REPLACEMENT
        );

        let native = match request() {
            RegistryConsolidation::Deactivate(input) => fixture.service.consolidate(input),
            RegistryConsolidation::Delete(input) => fixture.service.consolidate_delete(input),
        }
        .unwrap();
        assert_eq!(native.workflow_id.as_str(), "replacement");
        assert_eq!(
            fixture.service.fetch(&query(&native)).unwrap().1,
            REPLACEMENT
        );
        assert_ne!(fixture.active_bytes(), activation_before);
        assert_ne!(fixture.history(), history_before);
        for source in &sources {
            assert_eq!(fixture.root.join(&source.name).exists(), !deleting);
        }
    }
}

#[test]
fn web_activation_and_delete_compare_exact_state_without_touching_rejected_history() {
    let fixture = Fixture::new();
    let redactor = Redactor::new();
    let provider = fixture.web(&redactor);
    let deactivated = ActivationRecord {
        reason: "initial".into(),
    };
    let registered = provider
        .register(INLINE, Some(deactivated.clone()), &|_| true)
        .unwrap();
    let target = query(&registered);
    let revision = &registered.definition_revision;
    assert!(provider.workflow(&target).is_err());
    let initial_history = fixture.history();
    let initial_activation = fixture.active_bytes();

    assert!(matches!(
        provider.set_activation(&target, revision, true, None),
        Err(ProviderError::Conflict)
    ));
    assert!(matches!(
        provider.set_activation(&target, "stale", false, None),
        Err(ProviderError::Conflict)
    ));
    assert_eq!(fixture.active_bytes(), initial_activation);
    assert_eq!(fixture.history(), initial_history);

    let reactivated = provider
        .set_activation(&target, revision, false, None)
        .unwrap();
    assert_eq!(reactivated.origin_id, registered.origin_id);
    assert_eq!(provider.workflow(&target).unwrap().revision, *revision);
    assert_eq!(fixture.history(), initial_history);
    let activation_after = fixture.active_bytes();
    assert_eq!(
        provider
            .workflows(&RegistryFilter {
                active: Some(false),
                ..RegistryFilter::default()
            })
            .unwrap()
            .len(),
        0
    );

    let mut foreign = target.clone();
    foreign.origin_id = Some("foreign".into());
    assert!(provider.delete(&foreign, revision).is_err());
    assert!(matches!(
        provider.delete(&target, "stale"),
        Err(ProviderError::Conflict)
    ));
    assert!(matches!(
        provider.delete(&target, " "),
        Err(ProviderError::Invalid)
    ));
    assert_eq!(fixture.active_bytes(), activation_after);
    assert_eq!(fixture.history(), initial_history);
    assert_eq!(
        fs::read(fixture.root.join("sample/workflow.json")).unwrap(),
        INLINE
    );

    let removed = provider.delete(&target, revision).unwrap();
    assert_eq!(removed.origin_id, registered.origin_id);
    assert_eq!(removed.definition_revision, *revision);
    assert!(!fixture.root.join("sample").exists());
    assert!(provider.workflow(&target).is_err());
    assert!(
        fixture
            .history()
            .iter()
            .any(|(path, _, _)| path.contains("registry-before-"))
    );
}

#[test]
fn web_guarded_update_rejects_invalid_expansion_without_mutating_history_and_is_cas() {
    let fixture = Fixture::new();
    let redactor = Redactor::new();
    let provider = fixture.web(&redactor);
    let registered = provider.register(INLINE, None, &|_| true).unwrap();
    let target = query(&registered);
    let projected = provider.workflow(&target).unwrap();
    let mut forged = projected.definition.clone();
    forged["nodes"][0]["prompt"]["$nokoRetain"] = "forged".into();
    let initial_history = fixture.history();
    let initial_activation = fixture.active_bytes();
    assert!(matches!(
        provider.update(
            &target,
            &projected.revision,
            &serde_json::to_vec(&forged).unwrap(),
            &|_| true
        ),
        Err(ProviderError::Invalid)
    ));
    assert!(matches!(
        provider.update(&target, "stale", INLINE, &|_| true),
        Err(ProviderError::Conflict)
    ));
    assert_eq!(fixture.history(), initial_history);
    assert_eq!(fixture.active_bytes(), initial_activation);
    assert_eq!(
        fs::read(fixture.root.join("sample/workflow.json")).unwrap(),
        INLINE
    );

    let updated = std::thread::scope(|scope| {
        let provider = &provider;
        let target = &target;
        let projected = &projected;
        let a = scope.spawn(move || {
            let mut value = projected.definition.clone();
            value["description"] = "first edit".into();
            provider.update(
                target,
                &projected.revision,
                &serde_json::to_vec(&value).unwrap(),
                &|_| true,
            )
        });
        let b = scope.spawn(move || {
            let mut value = projected.definition.clone();
            value["description"] = "second edit".into();
            provider.update(
                target,
                &projected.revision,
                &serde_json::to_vec(&value).unwrap(),
                &|_| true,
            )
        });
        [a.join().unwrap(), b.join().unwrap()]
    });
    let successes = updated
        .iter()
        .filter_map(|revision| revision.as_ref().ok())
        .collect::<Vec<_>>();
    assert_eq!(successes.len(), 1);
    let current = provider.workflow(&target).unwrap();
    assert_eq!(&current.revision, successes[0]);
    let stored: serde_json::Value =
        serde_json::from_slice(&fs::read(fixture.root.join("sample/workflow.json")).unwrap())
            .unwrap();
    assert_eq!(stored["nodes"][0]["prompt"], "opaque input");
    assert_eq!(
        fixture
            .history()
            .iter()
            .filter(|(path, _, _)| path.ends_with("/manifest.json")
                && path.contains("registry-before-"))
            .count(),
        1
    );
}

#[test]
fn ask_and_web_display_apply_path_secret_and_depth_policy() {
    use noko_registry::gqlprovider::{projection, retain::RetainContext};
    let mut redactor = Redactor::new();
    redactor.register_secret("registered-credential");
    let context = RetainContext {
        principal_id: "ask",
        origin_id: "origin",
        revision: "revision",
    };
    let value = json!({
        "id": "sample",
        "description": "  summary\n at /private/path  ",
        "nodes": [
            {"id":"one", "addon":{"name":"agent","config":{"promptTemplate":"  edit\n  with whitespace\n"}}},
            {"id":"two", "addon":{"name":"agent","config":{"promptTemplate":"Please use the token value"}}},
            {"id":"three", "addon":{"name":"agent","config":{"promptTemplate":"registered-credential"}}},
            {"id":"four", "addon":{"name":"agent","config":{"promptTemplate":"open /private/path"}}}
        ]
    });
    let web = projection::project(b"test key", &context, &value, false, &redactor).unwrap();
    assert_eq!(web["description"], "summary at <path>");
    assert!(web["nodes"][0]["addon"]["$nokoRetain"].is_string());
    let ask = projection::project(b"test key", &context, &value, true, &redactor).unwrap();
    assert_eq!(
        ask["nodes"][0]["addon"]["config"]["promptTemplate"],
        "  edit\n  with whitespace\n"
    );
    assert!(ask["description"]["$nokoRetain"].is_string());
    for index in 1..4 {
        assert!(
            ask["nodes"][index]["addon"]["config"]["promptTemplate"]["$nokoRetain"].is_string()
        );
    }
    let deep = (0..10).fold(json!("leaf"), |child, _| json!({"child": child}));
    assert!(projection::project(b"test key", &context, &deep, false, &redactor).is_err());
    for node_file in [
        "../outside.json",
        "/outside.json",
        "node/../../outside.json",
    ] {
        let value = json!({"nodes":[{"id":"one","nodeFile":node_file}]});
        assert!(projection::project(b"test key", &context, &value, false, &redactor).is_err());
    }
    let relative = json!({
        "nodes":[{"id":"one", "nodeFile":"nodes/local.json"}],
        "steps":[{"id":"first", "stepFile":"steps/first.json"}]
    });
    assert_eq!(
        projection::project(b"test key", &context, &relative, false, &redactor).unwrap(),
        relative
    );

    let fixture = Fixture::new();
    let provider = fixture.web(&redactor);
    let mut input: serde_json::Value = serde_json::from_slice(INLINE).unwrap();
    input["nested"] = deep;
    assert!(matches!(
        provider.register(&serde_json::to_vec(&input).unwrap(), None, &|_| true),
        Err(ProviderError::Invalid)
    ));
    assert!(
        provider
            .workflows(&RegistryFilter::default())
            .unwrap()
            .is_empty()
    );
}
