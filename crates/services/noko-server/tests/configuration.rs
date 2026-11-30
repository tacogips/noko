#![cfg(unix)]

use noko_server::configuration::{ConfigurationStore, TransactionError};
use serde::{Deserialize, Serialize};

#[tokio::test]
async fn provider_snapshot_loads_persisted_generation() {
    use noko_graphql::configuration::{
        AppearanceInput, ConfigurationOperation, ConfigurationProvider, ModelCatalog,
    };
    use noko_server::configuration::provider::{
        ConfigurationDefaults, DurableConfigurationProvider,
    };
    use std::os::unix::fs::PermissionsExt;
    let directory = tempfile::tempdir().unwrap();
    std::fs::set_permissions(directory.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = directory.path().canonicalize().unwrap();
    let defaults = ConfigurationDefaults {
        profile: "default".into(),
        assistance: "on".into(),
        vendor: "vendor".into(),
        model: "model".into(),
        model_catalogs: vec![ModelCatalog {
            vendor: "vendor".into(),
            models: vec!["model".into()],
        }],
        color_scheme: "light".into(),
        color_options: vec!["light".into(), "dark".into()],
        http_enabled: false,
        http_port: 8080,
        bound_port: None,
    };
    let provider = DurableConfigurationProvider::new(
        ConfigurationStore::open(&path).unwrap(),
        defaults.clone(),
    )
    .unwrap();
    assert_eq!(provider.snapshot().unwrap().revision, 0);
    provider
        .mutate(ConfigurationOperation::Appearance(AppearanceInput {
            expected_revision: 0,
            expected_profile: "default".into(),
            color_scheme: "dark".into(),
        }))
        .await
        .unwrap();
    let reopened =
        DurableConfigurationProvider::new(ConfigurationStore::open(&path).unwrap(), defaults)
            .unwrap();
    let snapshot = reopened.snapshot().unwrap();
    assert_eq!(snapshot.revision, 1);
    assert_eq!(snapshot.profiles["default"].color_scheme, "dark");
}

#[derive(Debug, Serialize, Deserialize)]
struct State {
    revision: u32,
}

#[test]
fn snapshots_read_without_publishing() {
    use std::os::unix::fs::{MetadataExt, PermissionsExt};
    let directory = tempfile::tempdir().unwrap();
    std::fs::set_permissions(directory.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = directory.path().canonicalize().unwrap();
    let store = ConfigurationStore::open(&path).unwrap();
    let data = path.join("configuration.json");
    assert!(store.snapshot::<State>().unwrap().is_none());
    assert!(!data.exists());
    store
        .change(|_: Option<State>| -> Result<_, ()> { Ok((State { revision: 7 }, ())) })
        .unwrap();
    let before = std::fs::read(&data).unwrap();
    let inode = std::fs::metadata(&data).unwrap().ino();
    assert_eq!(store.snapshot::<State>().unwrap().unwrap().revision, 7);
    assert_eq!(std::fs::read(&data).unwrap(), before);
    assert_eq!(std::fs::metadata(&data).unwrap().ino(), inode);
}

#[test]
fn disk_transactions_persist_and_rejections_do_not_publish() {
    let directory = tempfile::tempdir().unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(directory.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = directory.path().canonicalize().unwrap();
    let store = ConfigurationStore::open(&path).unwrap();
    store
        .change(|previous: Option<State>| -> Result<_, ()> {
            assert!(previous.is_none());
            Ok((State { revision: 1 }, ()))
        })
        .unwrap();
    let rejected = store.change(|previous: Option<State>| -> Result<(State, ()), &str> {
        assert_eq!(previous.unwrap().revision, 1);
        Err("conflict")
    });
    assert!(matches!(
        rejected,
        Err(TransactionError::Rejected("conflict"))
    ));
    let reopened = ConfigurationStore::open(&path).unwrap();
    let revision = reopened
        .change(|previous: Option<State>| -> Result<_, ()> {
            let state = previous.unwrap();
            let revision = state.revision;
            Ok((state, revision))
        })
        .unwrap();
    assert_eq!(revision, 1);
}

mod workflow_paths {
    use std::{
        fs,
        os::unix::fs::{DirBuilderExt, MetadataExt, symlink},
        path::{Path, PathBuf},
    };

    use noko_graphql::configuration::{
        ConfigurationError, ConfigurationOperation, ConfigurationProvider, ConfigurationResult,
        ConfigurationView, ModelCatalog, ProfileInput, WorkflowDirectoryInput,
        WorkflowStorageInput,
    };
    use noko_server::configuration::{
        ConfigurationStore, WorkflowPathPolicy,
        provider::{ConfigurationDefaults, DurableConfigurationProvider},
    };
    use serde_json::json;

    struct Fixture {
        _temp: tempfile::TempDir,
        root: PathBuf,
    }

    impl Fixture {
        fn new() -> Self {
            let temp = tempfile::tempdir().unwrap();
            let root = temp.path().canonicalize().unwrap();
            for name in [
                "configuration",
                "profiles",
                "extra",
                "extra/a",
                "extra/z",
                "storage",
                "external",
                "cli",
                "cli/workflows",
            ] {
                fs::DirBuilder::new()
                    .mode(0o700)
                    .create(root.join(name))
                    .unwrap();
            }
            Self { _temp: temp, root }
        }

        fn path(&self, name: &str) -> PathBuf {
            self.root.join(name)
        }

        fn store(&self) -> ConfigurationStore {
            ConfigurationStore::open(&self.path("configuration")).unwrap()
        }

        fn provider(&self) -> DurableConfigurationProvider {
            let policy = WorkflowPathPolicy::new(
                &self.path("profiles"),
                &self.root,
                &self.path("cli"),
                &[self.path("extra")],
                &[self.path("storage")],
            )
            .unwrap();
            DurableConfigurationProvider::with_workflow_paths(self.store(), defaults(), policy)
                .unwrap()
        }
    }

    fn defaults() -> ConfigurationDefaults {
        ConfigurationDefaults {
            profile: "default".into(),
            assistance: "on".into(),
            vendor: "vendor".into(),
            model: "model".into(),
            model_catalogs: vec![ModelCatalog {
                vendor: "vendor".into(),
                models: vec!["model".into()],
            }],
            color_scheme: "light".into(),
            color_options: vec!["light".into(), "dark".into()],
            http_enabled: false,
            http_port: 8080,
            bound_port: None,
        }
    }

    fn path_string(path: &Path) -> String {
        path.to_str().unwrap().to_owned()
    }

    fn add(revision: i32, profile: &str, path: impl Into<String>) -> ConfigurationOperation {
        ConfigurationOperation::AddWorkflowDirectory(WorkflowDirectoryInput {
            expected_revision: revision,
            expected_profile: profile.into(),
            path: path.into(),
        })
    }

    fn storage(revision: i32, profile: &str, directory: Option<String>) -> ConfigurationOperation {
        ConfigurationOperation::UpdateWorkflowStorage(WorkflowStorageInput {
            expected_revision: revision,
            expected_profile: profile.into(),
            directory,
        })
    }

    fn view(result: ConfigurationResult) -> ConfigurationView {
        match result {
            ConfigurationResult::View(view) => *view,
            ConfigurationResult::Revision(_) => panic!("expected a full configuration view"),
        }
    }

    #[tokio::test]
    async fn legacy_state_gains_profile_paths_across_reopen_and_default_reset() {
        let fixture = Fixture::new();
        fixture.store().change(|_: Option<serde_json::Value>| -> Result<_, ()> {
            Ok((json!({
                "revision": 7, "active_profile": "default",
                "profiles": {"default": {
                    "assistance": "on", "vendor":"vendor", "model":"model", "color_scheme":"dark"
                }},
                "http_enabled": false, "http_port": 8080
            }), ()))
        }).unwrap();
        let provider = fixture.provider();
        let initial = provider
            .configuration()
            .await
            .unwrap()
            .workflow_storage
            .unwrap();
        assert!(initial.is_default);
        assert_eq!(
            initial.directory,
            path_string(&fixture.path("profiles/default"))
        );
        assert!(!fixture.path("profiles/default").exists());

        let added = provider
            .mutate(add(7, "default", "~/extra/z"))
            .await
            .unwrap();
        assert!(matches!(added, ConfigurationResult::Revision(revision)
            if revision.revision == 8 && revision.profile == "default"));
        provider
            .mutate(add(8, "default", "~/extra/a/."))
            .await
            .unwrap();
        provider
            .mutate(add(9, "default", path_string(&fixture.path("extra/a"))))
            .await
            .unwrap();
        let current = view(
            provider
                .mutate(storage(
                    10,
                    "default",
                    Some("~/storage/profile-data".into()),
                ))
                .await
                .unwrap(),
        );
        assert_eq!(current.revision, 11);
        assert_eq!(
            current.workflow_directories,
            [
                path_string(&fixture.path("extra/a")),
                path_string(&fixture.path("extra/z"))
            ]
        );
        let configured = current.workflow_storage.unwrap();
        assert!(!configured.is_default);
        assert_eq!(
            configured.directory,
            path_string(&fixture.path("storage/profile-data"))
        );
        assert_eq!(
            configured.cli_workflow_home,
            path_string(&fixture.path("cli"))
        );
        drop(provider);

        let reopened = fixture.provider();
        let selected = reopened.workflow_paths_snapshot().unwrap();
        assert_eq!(selected.revision, 11);
        assert_eq!(selected.profile, "default");
        assert_eq!(
            selected.workflows_root(),
            fixture.path("storage/profile-data/workflows")
        );
        assert_eq!(
            selected.packages_root(),
            fixture.path("storage/profile-data/packages")
        );
        assert!(selected.workflows_root().is_dir());
        assert!(selected.packages_root().is_dir());

        let profile = |expected_revision, expected_profile: &str, name: &str| ProfileInput {
            expected_revision,
            expected_profile: expected_profile.into(),
            name: name.into(),
        };
        reopened
            .mutate(ConfigurationOperation::CreateProfile(profile(
                11, "default", "other",
            )))
            .await
            .unwrap();
        let switched = view(
            reopened
                .mutate(ConfigurationOperation::SwitchProfile(profile(
                    12, "default", "other",
                )))
                .await
                .unwrap(),
        );
        assert!(switched.workflow_directories.is_empty());
        assert_eq!(
            switched.workflow_storage.unwrap().directory,
            path_string(&fixture.path("profiles/other"))
        );
        reopened
            .mutate(ConfigurationOperation::SwitchProfile(profile(
                13, "other", "default",
            )))
            .await
            .unwrap();
        let reset = view(
            reopened
                .mutate(storage(14, "default", Some(" \n ".into())))
                .await
                .unwrap(),
        );
        assert_eq!(reset.revision, 15);
        assert!(reset.workflow_storage.unwrap().is_default);
        assert!(fixture.path("profiles/default/workflows").is_dir());
        assert!(fixture.path("profiles/default/packages").is_dir());
        assert!(
            selected.workflows_root().is_dir(),
            "reset preserves prior workflow data"
        );
    }

    #[tokio::test]
    async fn path_and_revision_failures_preserve_disk_and_unrelated_entries() {
        let fixture = Fixture::new();
        let provider = fixture.provider();
        provider
            .mutate(add(0, "default", "~/extra/a"))
            .await
            .unwrap();
        let data_path = fixture.path("configuration/configuration.json");
        let baseline = fs::read(&data_path).unwrap();
        let inode = fs::metadata(&data_path).unwrap().ino();
        symlink(fixture.path("external"), fixture.path("storage/alias")).unwrap();
        symlink(fixture.path("external"), fixture.path("extra/alias")).unwrap();

        for operation in [
            add(1, "default", "~/extra/alias"),
            add(1, "default", "relative"),
            add(1, "default", "~/extra/a/../../external"),
            add(1, "default", path_string(&fixture.path("external"))),
            storage(1, "default", Some("~/storage/alias/escape".into())),
            storage(1, "default", Some("~/cli/workflows".into())),
            storage(1, "default", Some("~/profiles/other".into())),
        ] {
            assert!(matches!(
                provider.mutate(operation).await,
                Err(ConfigurationError::Invalid)
            ));
        }
        for (revision, profile) in [(0, "default"), (1, "other")] {
            let operation = storage(revision, profile, Some("~/storage/stale".into()));
            assert!(matches!(
                provider.mutate(operation).await,
                Err(ConfigurationError::Conflict)
            ));
        }
        assert_eq!(fs::read(&data_path).unwrap(), baseline);
        assert_eq!(fs::metadata(&data_path).unwrap().ino(), inode);
        assert!(!fixture.path("storage/stale").exists());
        assert!(!fixture.path("external/escape").exists());
        let store_without_paths =
            DurableConfigurationProvider::new(fixture.store(), defaults()).unwrap();
        assert!(matches!(
            store_without_paths
                .mutate(add(1, "default", "~/extra/z"))
                .await,
            Err(ConfigurationError::Unavailable)
        ));
        assert!(
            store_without_paths
                .configuration()
                .await
                .unwrap()
                .workflow_storage
                .is_none()
        );
        fs::rename(fixture.path("extra"), fixture.path("old-extra")).unwrap();
        fs::create_dir(fixture.path("extra")).unwrap();
        fs::create_dir(fixture.path("extra/a")).unwrap();
        assert!(matches!(
            provider.workflow_paths_snapshot(),
            Err(ConfigurationError::IoFailure)
        ));
        assert_eq!(fs::read(&data_path).unwrap(), baseline);
    }
    #[tokio::test]
    async fn partial_provision_retains_empty_directories_and_retry_preserves_replacement() {
        let fixture = Fixture::new();
        let provider = fixture.provider();
        provider
            .mutate(add(0, "default", "~/extra/a"))
            .await
            .unwrap();

        let data_path = fixture.path("configuration/configuration.json");
        let baseline = fs::read(&data_path).unwrap();
        let generation_inode = fs::metadata(&data_path).unwrap().ino();
        fs::create_dir(fixture.path("storage/partial")).unwrap();
        let blocked = fixture.path("storage/partial/packages");
        fs::write(&blocked, "keep me").unwrap();
        let update = || storage(1, "default", Some("~/storage/partial".into()));

        assert!(matches!(
            provider.mutate(update()).await,
            Err(ConfigurationError::Invalid)
        ));
        assert_eq!(fs::read(&data_path).unwrap(), baseline);
        assert_eq!(fs::metadata(&data_path).unwrap().ino(), generation_inode);
        assert_eq!(provider.workflow_paths_snapshot().unwrap().revision, 1);
        assert_eq!(fs::read_to_string(&blocked).unwrap(), "keep me");
        let workflow_root = fixture.path("storage/partial/workflows");
        assert_eq!(fs::read_dir(&workflow_root).unwrap().count(), 0);

        // An independent owner can replace a prepared path between attempts.
        let original = fixture.path("storage/previous-workflows");
        fs::rename(&workflow_root, &original).unwrap();
        fs::create_dir(&workflow_root).unwrap();
        let replacement_inode = fs::metadata(&workflow_root).unwrap().ino();
        let marker = workflow_root.join("external-marker");
        fs::write(&marker, "preserve").unwrap();
        fs::remove_file(&blocked).unwrap();

        let result = view(provider.mutate(update()).await.unwrap());
        assert_eq!(result.revision, 2);
        assert_eq!(
            result.workflow_storage.unwrap().directory,
            path_string(&fixture.path("storage/partial"))
        );
        assert!(blocked.is_dir());
        assert_eq!(
            fs::metadata(&workflow_root).unwrap().ino(),
            replacement_inode
        );
        assert_eq!(fs::read_to_string(marker).unwrap(), "preserve");
        assert!(original.is_dir());
    }
    struct Inventory {
        workflow: &'static str,
    }
    impl noko_server::configuration::InstanceInventory for Inventory {
        fn resolve(
            &self,
            profile: &str,
            identity: &str,
        ) -> Option<noko_workflow::instance::configuration::Definition> {
            (profile == "default" && identity == "opaque").then(|| {
                noko_workflow::instance::configuration::Definition {
                    identity: identity.into(),
                    workflow_id: self.workflow.into(),
                    source_identity: Some("source".into()),
                    display_name: None,
                    configuration: Default::default(),
                }
            })
        }
    }

    #[tokio::test]
    async fn instance_and_event_generations_survive_reopen_and_enforce_authority() {
        use async_graphql::Json;
        use noko_graphql::configuration::{EventSourceInput, WorkflowInstanceInput};
        use std::sync::Arc;
        let f = Fixture::new();
        let provider = f.provider().with_instance_inventory(Arc::new(Inventory {
            workflow: "workflow",
        }));
        let update = |revision| {
            ConfigurationOperation::UpdateWorkflowInstance(WorkflowInstanceInput {
                expected_revision: revision,
                expected_profile: "default".into(),
                identity: "opaque".into(),
                working_directory: Some(path_string(&f.path("extra/a"))),
                environment_file_path: None,
                environment_variable_updates: Some(Json(
                    json!({"SECRET": "sensitive-fixture-value-94a", "EMPTY": ""}),
                )),
                environment_variables_to_clear: None,
                environment_resolution: None,
                clear_environment_resolution: None,
                workflow_variables: Some(Json(json!({"number": 3}))),
            })
        };
        assert!(provider.mutate(update(0)).await.is_ok());
        assert!(matches!(
            provider.mutate(update(0)).await,
            Err(ConfigurationError::Conflict)
        ));
        let mut bad_path = update(1);
        if let ConfigurationOperation::UpdateWorkflowInstance(ref mut value) = bad_path {
            value.working_directory = Some(path_string(&f.path("external")));
        }
        assert!(matches!(
            provider.mutate(bad_path).await,
            Err(ConfigurationError::Invalid)
        ));
        let event = |revision, workflow: &str| {
            ConfigurationOperation::RegisterEventSource(EventSourceInput {
                expected_revision: revision,
                expected_profile: "default".into(),
                identity: "opaque".into(),
                source: Json(json!({"id":"event", "kind":"cron", "schedule":"* * * * *"})),
                binding: Json(
                    json!({"id":"binding", "sourceId":"event", "workflowName":workflow, "enabled":true, "inputMapping":{"mode":"event-input", "mirrorToHumanInput":true}}),
                ),
            })
        };
        assert!(matches!(
            provider.mutate(event(1, "other")).await,
            Err(ConfigurationError::Invalid)
        ));
        let mut mismatch = event(1, "workflow");
        if let ConfigurationOperation::RegisterEventSource(ref mut value) = mismatch {
            value.binding.0["sourceId"] = json!("wrong");
        }
        assert!(matches!(
            provider.mutate(mismatch).await,
            Err(ConfigurationError::Invalid)
        ));
        let mut malformed = event(1, "workflow");
        if let ConfigurationOperation::RegisterEventSource(ref mut value) = malformed {
            value.binding.0["enabled"] = json!("yes");
        }
        assert!(matches!(
            provider.mutate(malformed).await,
            Err(ConfigurationError::Invalid)
        ));
        let mut invalid_mapping = event(1, "workflow");
        if let ConfigurationOperation::RegisterEventSource(ref mut value) = invalid_mapping {
            value.binding.0["inputMapping"]["mirrorToHumanInput"] = json!("yes");
        }
        assert!(matches!(
            provider.mutate(invalid_mapping).await,
            Err(ConfigurationError::Invalid)
        ));
        let mut missing_template = event(1, "workflow");
        if let ConfigurationOperation::RegisterEventSource(ref mut value) = missing_template {
            value.binding.0["inputMapping"]["mode"] = json!("template");
        }
        assert!(matches!(
            provider.mutate(missing_template).await,
            Err(ConfigurationError::Invalid)
        ));
        assert_eq!(provider.instance_snapshot("opaque").unwrap().revision, 1);
        assert!(provider.mutate(event(1, "workflow")).await.is_ok());
        assert!(matches!(
            provider.mutate(event(1, "workflow")).await,
            Err(ConfigurationError::Conflict)
        ));
        let reopened = f.provider().with_instance_inventory(Arc::new(Inventory {
            workflow: "workflow",
        }));
        let snapshot = reopened.instance_snapshot("opaque").unwrap();
        assert_eq!(snapshot.revision, 2);
        assert_eq!(
            snapshot.instance.configuration.environment_variables["SECRET"],
            "sensitive-fixture-value-94a"
        );
        assert!(
            !snapshot
                .instance
                .configuration
                .environment_variables
                .contains_key("EMPTY")
        );
        assert_eq!(
            snapshot.instance.configuration.default_variables["number"],
            3
        );
        assert_eq!(snapshot.events.len(), 1);
        assert_eq!(snapshot.events[0].source.extra["schedule"], "* * * * *");
        assert_eq!(snapshot.events[0].binding.enabled, Some(true));
        assert_eq!(
            snapshot.events[0]
                .binding
                .input_mapping
                .as_ref()
                .unwrap()
                .mirror_to_human_input,
            Some(true)
        );
        assert!(reopened.instance_snapshot("unknown").is_err());
        let denied = f
            .provider()
            .with_instance_inventory(Arc::new(Inventory { workflow: "other" }));
        assert!(denied.instance_snapshot("opaque").is_err());
        assert!(matches!(
            denied.mutate(event(2, "other")).await,
            Err(ConfigurationError::Unavailable)
        ));
        let public = reopened.configuration().await.unwrap();
        assert_eq!(public.revision, 2);
        assert!(!format!("{:?}", public).contains("sensitive-fixture-value-94a"));
    }
}
