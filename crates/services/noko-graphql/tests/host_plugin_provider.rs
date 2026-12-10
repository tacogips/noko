#![cfg(unix)]

use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::PathBuf,
    sync::Arc,
    time::{SystemTime, UNIX_EPOCH},
};

use async_graphql::Request;
use async_graphql_parser::{
    parse_schema,
    types::{TypeKind, TypeSystemDefinition},
};
use noko_graphql::{
    Domain, GraphqlSchema, HostSurfaceProfile, RootKind, Scope,
    plugin::{HostPluginProvider, PluginPrincipal},
    registry::{HostWorkflowRegistryProvider, RegistryPrincipal},
};
use noko_plugin::{
    invocation::{
        InvocationEntry, InvocationRegistration, ManifestEntry, PluginInvocationRegistry, ScopeSet,
    },
    launcher::PluginLaunchHost,
    lifecycle::{PluginAdmission, PluginLifecycle},
    manifest::{MANIFEST_FILE, Platform, PluginId, PluginManifest},
    registry::PluginStore,
};
use noko_redact::Redactor;
use noko_registry::{catalog::Catalog, mutable::MutableRegistry, service::RegistryService};

const MANIFEST: &str = r#"
id = "fixture"
name = "Fixture Plugin"
version = "1.2.3"
min_noko_version = "1.0.0"
platforms = ["linux-x64", "linux-arm64", "darwin-x64", "darwin-arm64"]

[[actions]]
name = "read"
executable = "bin/fixture"
workflow_ids = ["noko/fixture-read"]
host_scopes = ["kv:read", "kv:write"]
"#;

struct Fixture {
    root: PathBuf,
    store: PluginStore,
    admission: PluginAdmission,
    registry: Arc<HostWorkflowRegistryProvider>,
}

impl Fixture {
    fn new() -> Self {
        let root = PathBuf::from("/tmp").join(format!(
            "noko-graphql-plugin-test-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(root.join("plugin/bin")).unwrap();
        fs::write(root.join("plugin").join(MANIFEST_FILE), MANIFEST).unwrap();
        let marker = root.join("launched");
        let executable = root.join("plugin/bin/fixture");
        fs::write(
            &executable,
            format!("#!/bin/sh\nprintf launched > '{}'\n", marker.display()),
        )
        .unwrap();
        fs::set_permissions(&executable, fs::Permissions::from_mode(0o700)).unwrap();
        for dir in [
            "workflows/.registry-state/locks",
            "workflows/.registry-state/transactions",
            "project",
            "history",
        ] {
            fs::create_dir_all(root.join(dir)).unwrap();
        }
        for dir in [
            "workflows/.registry-state",
            "workflows/.registry-state/transactions",
        ] {
            fs::set_permissions(root.join(dir), fs::Permissions::from_mode(0o700)).unwrap();
        }
        let root = root.canonicalize().unwrap();
        let store = PluginStore::create(&root.join("plugin-registry")).unwrap();
        let admission =
            PluginAdmission::new(Platform::LinuxX64, "1.0.0".parse().unwrap(), None).unwrap();
        PluginLifecycle::new(&store, &admission)
            .link(
                &root.join("plugin"),
                "2025-01-02T03:04:05Z".parse().unwrap(),
            )
            .unwrap();
        let owner = MutableRegistry::with_history_home(
            root.join("workflows"),
            root.clone(),
            root.join("history"),
        );
        let service = RegistryService::with_catalog(
            owner.clone(),
            Catalog::new(root.join("project"), root.clone(), owner),
        );
        let registry = Arc::new(
            HostWorkflowRegistryProvider::new(service, b"test-only-key".to_vec(), Redactor::new())
                .unwrap(),
        );
        Self {
            root,
            store,
            admission,
            registry,
        }
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

#[test]
fn fixture_registers_and_admits_real_plugin_without_launch() {
    let fixture = Fixture::new();
    let records = fixture.store.read().unwrap();
    assert_eq!(records.records().len(), 1);
    assert_eq!(records.records().next().unwrap().id().as_str(), "fixture");
    let id = PluginId::parse("fixture").unwrap();
    let admitted = PluginLifecycle::new(&fixture.store, &fixture.admission)
        .admit_enabled(&id)
        .unwrap();
    assert!(admitted.action("read").is_some());
    assert!(!fixture.root.join("launched").exists());
    let _ = &fixture.registry;
}

fn schema(fixture: &Fixture, profile: HostSurfaceProfile) -> GraphqlSchema {
    let store = PluginStore::open(&fixture.root.join("plugin-registry")).unwrap();
    let admission =
        PluginAdmission::new(Platform::LinuxX64, "1.0.0".parse().unwrap(), None).unwrap();
    let host = PluginLaunchHost {
        app_root: fixture.root.clone(),
        owner_home: fixture.root.clone(),
        worker_executable: PathBuf::from("/bin/true"),
        api_url: None,
        build_runtime_parent: None,
        build_tools: Default::default(),
    };
    let provider = HostPluginProvider::new(
        vec![store],
        admission,
        PluginInvocationRegistry::new(),
        host,
    );
    GraphqlSchema::with_plugins(profile, fixture.registry.clone(), Arc::new(provider))
}

fn principal() -> RegistryPrincipal {
    RegistryPrincipal {
        id: "fixture".into(),
        locally_trusted: true,
        authoring: true,
    }
}

#[test]
fn actual_schema_sdl_matches_mounted_inventory_on_each_profile() {
    use std::collections::BTreeSet;
    let fixture = Fixture::new();
    for profile in [
        HostSurfaceProfile::ServeMachine,
        HostSurfaceProfile::ServeBrowser,
        HostSurfaceProfile::CliLibrary,
        HostSurfaceProfile::NokoApp,
    ] {
        let schema = schema(&fixture, profile);
        let mut actual = BTreeSet::new();
        for item in parse_schema(schema.sdl()).unwrap().definitions {
            let TypeSystemDefinition::Type(definition) = item else {
                continue;
            };
            let kind = match definition.node.name.node.as_str() {
                "Query" => RootKind::Query,
                "Mutation" => RootKind::Mutation,
                _ => continue,
            };
            let TypeKind::Object(object) = definition.node.kind else {
                panic!("root is not object")
            };
            for field in object.fields {
                assert!(actual.insert((kind, field.node.name.node.to_string())));
            }
        }
        let expected: BTreeSet<_> = profile
            .roots()
            .filter(|field| matches!(field.domain, Domain::WorkflowRegistry | Domain::Plugins))
            .map(|field| (field.kind, field.name.to_owned()))
            .collect();
        assert_eq!(actual, expected);
    }
}

#[tokio::test]
async fn real_plugin_query_and_lifecycle_obey_scope_before_side_effects() {
    let fixture = Fixture::new();
    let schema = schema(&fixture, HostSurfaceProfile::ServeMachine);
    assert!(
        schema
            .execute(
                1024,
                Request::new("{ plugins { id } }"),
                Scope::Admin,
                principal()
            )
            .await
            .is_err()
    );
    let introspection = schema.execute_as(1024, Request::new(r#"{ __schema { queryType { fields { name } } mutationType { fields { name } } } }"#), Scope::Read, principal(), PluginPrincipal::Host).await.unwrap();
    assert!(
        introspection.errors.is_empty(),
        "{:?}",
        introspection.errors
    );
    let introspection = introspection.data.into_json().unwrap();
    for (root, expected) in [
        ("queryType", &["plugins", "plugin"][..]),
        (
            "mutationType",
            &["enablePlugin", "disablePlugin", "runPluginAction"][..],
        ),
    ] {
        let fields = introspection["__schema"][root]["fields"]
            .as_array()
            .unwrap();
        for name in expected {
            assert!(fields.iter().any(|field| field["name"] == *name));
        }
    }
    let log_path = fixture
        .store
        .paths(&PluginId::parse("fixture").unwrap())
        .log_file();
    fs::write(
        log_path,
        format!(
            "{}\n{}",
            "x".repeat(1024 * 1024),
            "{\"level\":\"info\",\"message\":\"synthetic secret\"}\n".repeat(70)
        ),
    )
    .unwrap();
    let read = schema
        .execute_as(
            1024,
            Request::new(
                r#"{ plugins { id enabled actions } plugin(id:"fixture") { id enabled actions logs { level message } } }"#,
            ),
            Scope::Read,
            principal(),
            PluginPrincipal::Host,
        )
        .await
        .unwrap();
    assert!(read.errors.is_empty(), "{:?}", read.errors);
    let data = read.data.into_json().unwrap();
    assert_eq!(data["plugins"][0]["id"], "fixture");
    assert_eq!(data["plugin"]["actions"][0], "read");
    let logs = data["plugin"]["logs"].as_array().unwrap();
    assert_eq!(logs.len(), 64);
    assert!(
        logs.iter()
            .all(|entry| entry["level"] == "info" && entry["message"] == "[REDACTED]")
    );
    assert!(!data.to_string().contains("synthetic secret"));
    let mismatch = r#"mutation { runPluginAction(id:"fixture", action:"wrong", workflow:"noko/fixture-read") { accepted } }"#;
    let rejected = schema
        .execute_as(
            1024,
            Request::new(mismatch),
            Scope::Operate,
            principal(),
            PluginPrincipal::Host,
        )
        .await
        .unwrap();
    assert!(rejected.errors.is_empty(), "{:?}", rejected.errors);
    assert_eq!(
        rejected.data.into_json().unwrap()["runPluginAction"]["accepted"],
        false
    );
    assert!(!fixture.root.join("launched").exists());
    let disable =
        r#"mutation { disablePlugin(id:"fixture") { accepted plugin { enabled } error } }"#;
    assert!(
        schema
            .execute_as(
                1024,
                Request::new(disable),
                Scope::Operate,
                principal(),
                PluginPrincipal::Host
            )
            .await
            .is_err()
    );
    assert!(
        fixture
            .store
            .read()
            .unwrap()
            .records()
            .next()
            .unwrap()
            .enabled()
    );
    let denied_run = r#"mutation { runPluginAction(id:"fixture", action:"read", workflow:"noko/fixture-read") { accepted } }"#;
    assert!(
        schema
            .execute_as(
                1024,
                Request::new(denied_run),
                Scope::Read,
                principal(),
                PluginPrincipal::Host
            )
            .await
            .is_err()
    );
    assert!(!fixture.root.join("launched").exists());
    let changed = schema
        .execute_as(
            1024,
            Request::new(disable),
            Scope::Admin,
            principal(),
            PluginPrincipal::Host,
        )
        .await
        .unwrap();
    assert!(changed.errors.is_empty(), "{:?}", changed.errors);
    assert_eq!(
        changed.data.into_json().unwrap()["disablePlugin"]["accepted"],
        true
    );
    assert!(
        !fixture
            .store
            .read()
            .unwrap()
            .records()
            .next()
            .unwrap()
            .enabled()
    );
    let enable = r#"mutation { enablePlugin(id:"fixture") { accepted plugin { enabled } error } }"#;
    let changed = schema
        .execute_as(
            1024,
            Request::new(enable),
            Scope::Admin,
            principal(),
            PluginPrincipal::Host,
        )
        .await
        .unwrap();
    assert!(changed.errors.is_empty(), "{:?}", changed.errors);
    assert_eq!(
        changed.data.into_json().unwrap()["enablePlugin"]["accepted"],
        true
    );
    assert!(
        fixture
            .store
            .read()
            .unwrap()
            .records()
            .next()
            .unwrap()
            .enabled()
    );
}

#[tokio::test]
async fn active_and_revoked_plugin_credentials_never_gain_owner_authority() {
    use std::time::{Duration, Instant};
    let fixture = Fixture::new();
    let schema = schema(&fixture, HostSurfaceProfile::ServeMachine);
    let invocations = PluginInvocationRegistry::new();
    let now = Instant::now();
    let manifest = PluginManifest::parse(MANIFEST).unwrap();
    let lease = invocations
        .issue(
            InvocationRegistration {
                entry: InvocationEntry::for_manifest(&manifest, ManifestEntry::Action("read"))
                    .unwrap(),
                workflow_session_id: None,
                caller_ceiling: ScopeSet::default(),
                confinement_established: true,
                expires_at: now + Duration::from_secs(30),
            },
            now,
        )
        .unwrap();
    let invocation = invocations
        .authenticate_plugin_socket(Some(lease.token().expose_secret()), now)
        .unwrap();
    for live in [true, false] {
        if !live {
            invocations.revoke(lease.invocation_id());
        }
        let plugin_identity = PluginPrincipal::Invocation(invocation.clone());
        let query = schema
            .execute_as(
                1024,
                Request::new(r#"{ plugin(id:"fixture") { id } }"#),
                Scope::Admin,
                principal(),
                plugin_identity.clone(),
            )
            .await;
        assert!(query.is_err());
        assert!(
            schema
                .execute_as(
                    1024,
                    Request::new("{ workflows { workflows { workflowId } } }"),
                    Scope::Admin,
                    principal(),
                    plugin_identity.clone()
                )
                .await
                .is_err()
        );
        let mutation = schema
            .execute_as(
                1024,
                Request::new(r#"mutation { disablePlugin(id:"fixture") { accepted } }"#),
                Scope::Admin,
                principal(),
                plugin_identity,
            )
            .await;
        assert!(mutation.is_err());
        assert!(
            fixture
                .store
                .read()
                .unwrap()
                .records()
                .next()
                .unwrap()
                .enabled()
        );
        assert!(!fixture.root.join("launched").exists());
    }
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn harmless_action_runs_through_actual_sandbox() {
    use std::os::unix::net::UnixListener;
    let fixture = Fixture::new();
    let executable = fixture.root.join("plugin/bin/fixture");
    fs::write(
        &executable,
        "#!/bin/sh\nprintf 'untrusted action output'\nexit 0\n",
    )
    .unwrap();
    fs::set_permissions(&executable, fs::Permissions::from_mode(0o700)).unwrap();
    PluginLifecycle::new(&fixture.store, &fixture.admission)
        .set_trust(
            &PluginId::parse("fixture").unwrap(),
            noko_plugin::registry::PluginTrustTier::Write,
        )
        .unwrap();
    let app = fixture.root.join("app");
    fs::create_dir_all(app.join("plugin")).unwrap();
    let _socket = UnixListener::bind(app.join("plugin/plugin-api.sock")).unwrap();
    let worker = fixture.root.join("worker");
    fs::write(&worker, "#!/bin/sh\nexit 0\n").unwrap();
    fs::set_permissions(&worker, fs::Permissions::from_mode(0o700)).unwrap();
    let provider = HostPluginProvider::new(
        vec![PluginStore::open(&fixture.root.join("plugin-registry")).unwrap()],
        PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None).unwrap(),
        PluginInvocationRegistry::new(),
        PluginLaunchHost {
            app_root: app,
            owner_home: fixture.root.clone(),
            worker_executable: worker,
            api_url: None,
            build_runtime_parent: None,
            build_tools: Default::default(),
        },
    );
    let schema = GraphqlSchema::with_plugins(
        HostSurfaceProfile::ServeMachine,
        fixture.registry.clone(),
        Arc::new(provider),
    );
    let result = schema.execute_as(1024, Request::new(r#"mutation { runPluginAction(id:"fixture",action:"read",workflow:"noko/fixture-read") { accepted exitCode error } }"#), Scope::Operate, principal(), PluginPrincipal::Host).await.unwrap();
    assert!(result.errors.is_empty(), "{:?}", result.errors);
    let result = result.data.into_json().unwrap();
    assert_eq!(result["runPluginAction"]["accepted"], true, "{result}");
    assert_eq!(result["runPluginAction"]["exitCode"], 0);
    assert!(!result.to_string().contains("untrusted action output"));
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn plugin_action_child_inherits_only_declared_and_caller_scopes() {
    use std::{
        os::unix::net::UnixListener,
        time::{Duration, Instant},
    };
    use zeroize::Zeroizing;

    let fixture = Fixture::new();
    let executable = fixture.root.join("plugin/bin/fixture");
    fs::write(
        &executable,
        r#"#!/bin/sh
set -eu
umask 077
printf '%s\n' "$NOKO_PLUGIN_AUTH_TOKEN" > "$NOKO_PLUGIN_STATE_DIR/lease"
while [ ! -e "$NOKO_PLUGIN_STATE_DIR/done" ]; do /bin/sleep 0.05; done
"#,
    )
    .unwrap();
    fs::set_permissions(&executable, fs::Permissions::from_mode(0o700)).unwrap();
    PluginLifecycle::new(&fixture.store, &fixture.admission)
        .set_trust(
            &PluginId::parse("fixture").unwrap(),
            noko_plugin::registry::PluginTrustTier::Write,
        )
        .unwrap();
    let app = fixture.root.join("app");
    fs::create_dir_all(app.join("plugin")).unwrap();
    let _socket = UnixListener::bind(app.join("plugin/plugin-api.sock")).unwrap();
    let worker = fixture.root.join("worker");
    fs::write(&worker, "#!/bin/sh\nexit 0\n").unwrap();
    fs::set_permissions(&worker, fs::Permissions::from_mode(0o700)).unwrap();
    let invocations = PluginInvocationRegistry::new();
    let parent_manifest = PluginManifest::parse(
        r#"
id = "fixture"
name = "Parent"
version = "1.0.0"
[[actions]]
name = "parent"
executable = "bin/parent"
host_scopes = ["plugin:run", "kv:read"]
"#,
    )
    .unwrap();
    let now = Instant::now();
    let lease = invocations
        .issue(
            InvocationRegistration {
                entry: InvocationEntry::for_manifest(
                    &parent_manifest,
                    ManifestEntry::Action("parent"),
                )
                .unwrap(),
                workflow_session_id: None,
                caller_ceiling: ScopeSet::new(["plugin:run", "kv:read"]).unwrap(),
                confinement_established: true,
                expires_at: now + Duration::from_secs(60),
            },
            now,
        )
        .unwrap();
    let parent = invocations
        .authenticate_plugin_socket(Some(lease.token().expose_secret()), now)
        .unwrap();
    let provider = HostPluginProvider::new(
        vec![PluginStore::open(&fixture.root.join("plugin-registry")).unwrap()],
        PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None).unwrap(),
        invocations.clone(),
        PluginLaunchHost {
            app_root: app,
            owner_home: fixture.root.clone(),
            worker_executable: worker,
            api_url: None,
            build_runtime_parent: None,
            build_tools: Default::default(),
        },
    );
    let schema = GraphqlSchema::with_plugins(
        HostSurfaceProfile::ServeMachine,
        fixture.registry.clone(),
        Arc::new(provider),
    );
    let state = fixture
        .store
        .paths(&PluginId::parse("fixture").unwrap())
        .state;
    let launch = schema.execute_as(1024, Request::new(r#"mutation { runPluginAction(id:"fixture",action:"read",workflow:"noko/fixture-read") { accepted exitCode } }"#), Scope::Operate, principal(), PluginPrincipal::Invocation(parent));
    let inspect = async {
        let token = tokio::time::timeout(Duration::from_secs(25), async {
            loop {
                if let Ok(token) = fs::read_to_string(state.join("lease")) {
                    let token = Zeroizing::new(token);
                    if token.trim().len() == 52 {
                        break token;
                    }
                }
                tokio::time::sleep(Duration::from_millis(15)).await;
            }
        })
        .await
        .unwrap();
        let child = invocations
            .authenticate_plugin_socket(Some(token.trim()), Instant::now())
            .unwrap();
        let context = child.context(Instant::now()).unwrap();
        assert_eq!(
            context.effective_scopes(),
            &ScopeSet::new(["kv:read"]).unwrap()
        );
        assert!(!context.effective_scopes().contains("kv:write"));
        fs::remove_file(state.join("lease")).unwrap();
        fs::write(state.join("done"), "done").unwrap();
    };
    tokio::pin!(launch);
    tokio::select! {
        result = &mut launch => panic!("plugin launch ended before lease became available: {result:?}"),
        () = inspect => {}
    }
    let result = launch.await.unwrap();
    assert!(result.errors.is_empty(), "{:?}", result.errors);
    let result = result.data.into_json().unwrap();
    assert_eq!(result["runPluginAction"]["accepted"], true);
    assert_eq!(result["runPluginAction"]["exitCode"], 0);
}
