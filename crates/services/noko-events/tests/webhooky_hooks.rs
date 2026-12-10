use std::sync::atomic::{AtomicUsize, Ordering};

use noko_events::{
    DispatchOutcome, EventDispatcher, EventEnvelope, EventError, EventRule,
    contract::DispatchFuture, sources::webhooky::WebhookyIngest,
};

#[derive(Default)]
struct Counter(AtomicUsize);
impl EventDispatcher for Counter {
    fn dispatch<'a>(&'a self, _: &'a EventEnvelope, _: &'a EventRule) -> DispatchFuture<'a> {
        Box::pin(async move {
            self.0.fetch_add(1, Ordering::SeqCst);
            Ok(DispatchOutcome::Dispatched {
                session_id: "fixture".into(),
            })
        })
    }
}
fn rule() -> EventRule {
    EventRule {
        id: "rule".into(),
        source: "relay".into(),
        workflow: "workflow".into(),
        input_template: serde_json::json!({}),
    }
}
#[tokio::test]
async fn webhooky_fetched_dropped_by_default() -> Result<(), EventError> {
    let mut ingest = WebhookyIngest::new("relay".into(), false);
    let counter = Counter::default();
    assert!(
        !ingest
            .ingest(
                br#"{"t":1,"fetched":true,"payload":{}}"#,
                false,
                &[rule()],
                &counter
            )
            .await?
    );
    assert_eq!(counter.0.load(Ordering::SeqCst), 0);
    Ok(())
}
#[tokio::test]
async fn webhooky_canonical_dedupe() -> Result<(), EventError> {
    let mut ingest = WebhookyIngest::new("relay".into(), false);
    let counter = Counter::default();
    assert!(
        ingest
            .ingest(
                br#"{"t":1,"fetched":false,"payload":{"a":1,"b":2}}"#,
                false,
                &[rule()],
                &counter
            )
            .await?
    );
    assert!(
        !ingest
            .ingest(
                br#"{"t":1,"fetched":false,"payload":{"b":2,"a":1}}"#,
                false,
                &[rule()],
                &counter
            )
            .await?
    );
    assert_eq!(counter.0.load(Ordering::SeqCst), 1);
    Ok(())
}
#[tokio::test]
async fn webhooky_read_only_no_dispatch() -> Result<(), EventError> {
    let dir = tempfile::tempdir().unwrap();
    let receipts = std::sync::Arc::new(noko_events::receipts::ReceiptLog::open(
        &dir.path().canonicalize().unwrap(),
        "receipts.jsonl",
    )?);
    let mut ingest =
        WebhookyIngest::new("relay".into(), false).with_receipts(Some(receipts.clone()));
    let counter = Counter::default();
    assert!(
        !ingest
            .ingest(
                br#"{"t":1,"fetched":false,"payload":{}}"#,
                true,
                &[rule()],
                &counter
            )
            .await?
    );
    assert_eq!(counter.0.load(Ordering::SeqCst), 0);
    assert!(matches!(
        receipts.read_all()?[0].outcome,
        DispatchOutcome::Skipped { .. }
    ));
    Ok(())
}

#[tokio::test]
async fn webhooky_continues_after_rule_failure_and_records_dedupe() {
    struct Failing(std::sync::Mutex<Vec<String>>);
    impl EventDispatcher for Failing {
        fn dispatch<'a>(
            &'a self,
            envelope: &'a EventEnvelope,
            rule: &'a EventRule,
        ) -> DispatchFuture<'a> {
            Box::pin(async move {
                assert_eq!(
                    envelope.event_id,
                    "relay:c8b017e51237d320da8ab443e394c680c56f80ce2d17f5dfc1253f8bd3f763f0"
                );
                self.0.lock().unwrap().push(rule.id.clone());
                if rule.id == "first" {
                    Err(EventError::Invalid("failure".into()))
                } else {
                    Ok(DispatchOutcome::Dispatched {
                        session_id: "s".into(),
                    })
                }
            })
        }
    }
    let dispatcher = Failing(std::sync::Mutex::new(Vec::new()));
    let mut first = rule();
    first.id = "first".into();
    let mut second = rule();
    second.id = "second".into();
    let mut ingest = WebhookyIngest::new("relay".into(), false);
    let line = br#"{"t":1,"payload":{"a":1,"b":2}}"#;
    assert!(
        ingest
            .ingest(line, false, &[first.clone(), second.clone()], &dispatcher)
            .await
            .unwrap()
    );
    assert!(
        !ingest
            .ingest(line, false, &[first, second], &dispatcher)
            .await
            .unwrap()
    );
    assert_eq!(*dispatcher.0.lock().unwrap(), ["first", "second"]);
}

#[test]
fn plugin_hook_scope_and_event_contract() {
    use noko_plugin::{
        auth::HttpBearerDispatch,
        invocation::{
            InvocationEntry, InvocationRegistration, ManifestEntry, PluginInvocationRegistry,
            ScopeSet,
        },
        manifest::PluginManifest,
    };
    use std::time::{Duration, Instant};
    let manifest = PluginManifest::parse(
        r#"
id = "fixture"
name = "Fixture"
version = "1.0.0"
[[events]]
name = "finish"
on = ["session.completed"]
executable = "bin/hook"
host_scopes = ["events:emit:fixture", "kv:write"]
"#,
    )
    .unwrap();
    let payload = serde_json::json!({"id":"synthetic"});
    let event = noko_events::plugin_hooks::event_envelope(
        &manifest,
        "finish",
        "session.completed",
        &payload,
    )
    .unwrap();
    assert_eq!(
        event,
        serde_json::json!({"event_name":"session.completed", "payload":payload})
    );
    assert!(
        noko_events::plugin_hooks::event_envelope(&manifest, "finish", "session.started", &payload)
            .is_err()
    );
    assert!(
        noko_events::plugin_hooks::event_envelope(&manifest, "finish", "other.event", &payload)
            .is_err()
    );
    let registry = PluginInvocationRegistry::new();
    let now = Instant::now();
    let lease = registry
        .issue(
            InvocationRegistration {
                entry: InvocationEntry::for_manifest(&manifest, ManifestEntry::Event("finish"))
                    .unwrap(),
                workflow_session_id: None,
                caller_ceiling: ScopeSet::new(["events:emit:fixture"]).unwrap(),
                confinement_established: true,
                expires_at: now + Duration::from_secs(30),
            },
            now,
        )
        .unwrap();
    let HttpBearerDispatch::Plugin(principal) =
        registry.dispatch_http_bearer(Some(lease.token().expose_secret()), now)
    else {
        panic!("issued token rejected")
    };
    let context = principal.context(now).unwrap();
    assert!(context.effective_scopes().contains("events:emit:fixture"));
    assert!(!context.effective_scopes().contains("kv:write"));
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn plugin_hook_scoped_token_and_event_json() {
    use noko_events::plugin_hooks::{HookTarget, deliver};
    use noko_plugin::{
        auth::HttpBearerDispatch,
        invocation::{PluginInvocationRegistry, ScopeSet},
        launcher::{PluginLaunchHost, PluginLaunchOptions, PluginLauncher},
        lifecycle::{PluginAdmission, PluginLifecycle},
        manifest::{MANIFEST_FILE, Platform},
        registry::PluginStore,
    };
    use std::{
        fs,
        os::unix::{fs::PermissionsExt, net::UnixListener},
        time::{Duration, Instant},
    };
    use tokio_util::sync::CancellationToken;
    let temp = tempfile::tempdir_in("/tmp").unwrap();
    let base = temp.path().canonicalize().unwrap();
    let app = base.join("app");
    let owner = base.join("owner");
    let root = base.join("source");
    fs::create_dir_all(app.join("plugin")).unwrap();
    fs::create_dir(&owner).unwrap();
    fs::create_dir_all(root.join("bin")).unwrap();
    let _socket = UnixListener::bind(app.join("plugin/plugin-api.sock")).unwrap();
    let worker = base.join("worker");
    fs::write(&worker, "#!/bin/sh\nexit 0\n").unwrap();
    fs::set_permissions(&worker, fs::Permissions::from_mode(0o700)).unwrap();
    let script = root.join("bin/hook");
    fs::write(&script, "#!/bin/sh\nprintf '%s' \"$NOKO_PLUGIN_AUTH_TOKEN\" > \"$NOKO_PLUGIN_STATE_DIR/token\"\nprintf '%s' \"$NOKO_PLUGIN_EVENT_JSON\" > \"$NOKO_PLUGIN_STATE_DIR/event\"\n/bin/sleep 2\n").unwrap();
    fs::set_permissions(&script, fs::Permissions::from_mode(0o700)).unwrap();
    fs::write(root.join(MANIFEST_FILE), "id = 'fixture'\nname = 'Fixture'\nversion = '1.0.0'\n[[events]]\nname = 'finish'\non = ['session.completed']\nexecutable = 'bin/hook'\nhost_scopes = ['events:emit:fixture', 'kv:write']\n").unwrap();
    let store = PluginStore::create(&base.join("private")).unwrap();
    let admission =
        PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None).unwrap();
    let record = PluginLifecycle::new(&store, &admission)
        .link(&root, "2025-01-02T03:04:05Z".parse().unwrap())
        .unwrap();
    let host = PluginLaunchHost {
        app_root: app,
        owner_home: owner,
        worker_executable: worker,
        api_url: None,
        build_runtime_parent: None,
        build_tools: Default::default(),
    };
    let registry = PluginInvocationRegistry::new();
    let stores = [&store];
    let launcher = PluginLauncher::new(&registry, &stores, &admission, &host, &|_| {
        Ok(Box::new(()) as Box<dyn Send>)
    });
    let mut options = PluginLaunchOptions::isolated(Duration::from_secs(10));
    options.caller_ceiling = ScopeSet::new(["events:emit:fixture"]).unwrap();
    let payload = serde_json::json!({"id":"synthetic"});
    let state = store.paths(record.id()).state;
    let delivery = deliver(
        &launcher,
        HookTarget {
            store: &store,
            admission: &admission,
            plugin: record.id(),
            hook_name: "finish",
        },
        "session.completed",
        &payload,
        options,
        CancellationToken::new(),
    );
    let observe = async {
        for _ in 0..500 {
            if let (Ok(token), Ok(event)) = (
                fs::read_to_string(state.join("token")),
                fs::read_to_string(state.join("event")),
            ) {
                let HttpBearerDispatch::Plugin(principal) =
                    registry.dispatch_http_bearer(Some(&token), Instant::now())
                else {
                    panic!("hook token rejected")
                };
                let context = principal.context(Instant::now()).unwrap();
                assert!(context.effective_scopes().contains("events:emit:fixture"));
                assert!(!context.effective_scopes().contains("kv:write"));
                assert_eq!(
                    serde_json::from_str::<serde_json::Value>(&event).unwrap(),
                    serde_json::json!({"event_name":"session.completed", "payload":payload})
                );
                return true;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        false
    };
    let (result, observed) = tokio::join!(delivery, observe);
    assert_eq!(result.unwrap().exit_code, 0);
    assert!(observed, "hook did not publish its synthetic test state");
}
