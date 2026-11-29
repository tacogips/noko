use noko_distributed::worker::{PluginClaims, WorkerExecutor};
use noko_session::{
    contracts::{
        AdapterFuture, NodeOutcome, PluginAction, PluginError, PluginExecutionRequest,
        PluginExecutor, PluginResolver,
    },
    model::FailureKind,
};
use noko_workflow::{
    model::PluginId,
    plugin::{AuthorizedPluginTarget, ResolvedPluginAction},
};
use serde_json::Value;
use std::{
    path::PathBuf,
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
};
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct Counts {
    resolver: AtomicUsize,
    executor: AtomicUsize,
    resolved: Mutex<Vec<AuthorizedPluginTarget>>,
    executed: Mutex<Vec<AuthorizedPluginTarget>>,
}
struct Adapter(Arc<Counts>);
impl PluginResolver for Adapter {
    fn resolve(&self, target: &AuthorizedPluginTarget) -> Result<PluginAction, PluginError> {
        self.0.resolver.fetch_add(1, Ordering::SeqCst);
        self.0.resolved.lock().unwrap().push(target.clone());
        Ok(PluginAction {
            target: target.clone(),
        })
    }
}
impl PluginExecutor for Adapter {
    fn execute<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.0.executor.fetch_add(1, Ordering::SeqCst);
        self.0.executed.lock().unwrap().push(target.clone());
        Box::pin(async {
            Ok(NodeOutcome {
                output: Value::Null,
            })
        })
    }
}
fn action(canonical: &str, version: &str, digest: &str) -> ResolvedPluginAction {
    ResolvedPluginAction {
        canonical_id: PluginId::new(canonical).unwrap(),
        package_id: "pkg".into(),
        action_name: "read".into(),
        version: version.into(),
        integrity_digest: digest.into(),
        manifest_root: PathBuf::new(),
        entrypoint: PathBuf::new(),
        enabled: true,
    }
}
fn target(version: &str, digest: &str) -> AuthorizedPluginTarget {
    AuthorizedPluginTarget::ManifestAction {
        package_id: "pkg".into(),
        action_name: "read".into(),
        version: version.into(),
        integrity_digest: digest.into(),
    }
}
fn request() -> PluginExecutionRequest {
    PluginExecutionRequest {
        operation_id: "session/execution".into(),
        input: Value::Null,
        attachments: vec![],
        cancel: CancellationToken::new(),
    }
}
fn worker(counts: &Arc<Counts>) -> WorkerExecutor {
    let mut worker = WorkerExecutor::default();
    worker
        .allowed_plugins
        .insert(PluginId::new("pkg/read").unwrap());
    worker.resolver = Some(Arc::new(Adapter(counts.clone())));
    worker.executor = Some(Arc::new(Adapter(counts.clone())));
    worker
}
fn claims<'a>(target: Option<&'a AuthorizedPluginTarget>) -> PluginClaims<'a> {
    PluginClaims {
        plugin_id: "pkg/read",
        preflight_target: target,
        version: Some("1"),
        integrity_digest: Some("A"),
        placed_workflow: true,
    }
}
fn assert_no_calls(counts: &Counts) {
    assert_eq!(counts.resolver.load(Ordering::SeqCst), 0);
    assert_eq!(counts.executor.load(Ordering::SeqCst), 0);
}
#[tokio::test]
async fn denies_canonical_mismatch_ambiguity_and_preflight_drift_before_adapters() {
    let counts = Arc::new(Counts::default());
    let mut worker = worker(&counts);
    let exact = target("1", "A");
    let drift = target("2", "B");
    worker.actions = vec![action("other/write", "1", "A")];
    assert_eq!(
        worker
            .execute_plugin(&claims(Some(&exact)), &request())
            .await,
        Err(FailureKind::PolicyBlocked)
    );
    worker.actions = vec![action("pkg/read", "1", "A"), action("pkg/read", "2", "B")];
    assert_eq!(
        worker
            .execute_plugin(&claims(Some(&exact)), &request())
            .await,
        Err(FailureKind::PolicyBlocked)
    );
    worker.actions.pop();
    assert_eq!(
        worker.execute_plugin(&claims(None), &request()).await,
        Err(FailureKind::PolicyBlocked)
    );
    assert_eq!(
        worker
            .execute_plugin(&claims(Some(&drift)), &request())
            .await,
        Err(FailureKind::PolicyBlocked)
    );
    assert_no_calls(&counts);
    assert!(
        worker
            .execute_plugin(&claims(Some(&exact)), &request())
            .await
            .is_ok()
    );
    assert_eq!(counts.resolver.load(Ordering::SeqCst), 1);
    assert_eq!(counts.executor.load(Ordering::SeqCst), 1);
    assert_eq!(*counts.resolved.lock().unwrap(), vec![exact.clone()]);
    assert_eq!(*counts.executed.lock().unwrap(), vec![exact]);
}
#[tokio::test]
async fn denies_missing_adapters_and_privileged_alias_before_resolution() {
    let counts = Arc::new(Counts::default());
    let mut worker = worker(&counts);
    worker.actions.push(action("pkg/read", "1", "A"));
    let exact = target("1", "A");
    worker.resolver = None;
    assert_eq!(
        worker
            .execute_plugin(&claims(Some(&exact)), &request())
            .await,
        Err(FailureKind::PolicyBlocked)
    );
    worker.resolver = Some(Arc::new(Adapter(counts.clone())));
    worker.executor = None;
    assert_eq!(
        worker
            .execute_plugin(&claims(Some(&exact)), &request())
            .await,
        Err(FailureKind::PolicyBlocked)
    );
    worker.executor = Some(Arc::new(Adapter(counts.clone())));
    let denied = PluginId::new("noko/git-push").unwrap();
    worker.allowed_plugins.insert(denied.clone());
    worker.catalog.allowed.insert(denied);
    let claim = PluginClaims {
        plugin_id: "vemna/git-push",
        preflight_target: None,
        version: None,
        integrity_digest: None,
        placed_workflow: false,
    };
    assert_eq!(
        worker.execute_plugin(&claim, &request()).await,
        Err(FailureKind::PolicyBlocked)
    );
    assert_no_calls(&counts);
}
#[tokio::test]
async fn legacy_aliases_execute_only_the_exact_worker_target() {
    let counts = Arc::new(Counts::default());
    let mut worker = worker(&counts);
    let id = PluginId::new("noko/read").unwrap();
    worker.allowed_plugins.insert(id.clone());
    worker.catalog.allowed.insert(id.clone());
    let exact = AuthorizedPluginTarget::BuiltIn { canonical_id: id };
    for alias in ["vemna/read", "riela/read"] {
        let claim = PluginClaims {
            plugin_id: alias,
            preflight_target: Some(&exact),
            version: None,
            integrity_digest: None,
            placed_workflow: true,
        };
        assert!(worker.execute_plugin(&claim, &request()).await.is_ok());
    }
    assert_eq!(counts.resolver.load(Ordering::SeqCst), 2);
    assert_eq!(counts.executor.load(Ordering::SeqCst), 2);
    assert_eq!(
        *counts.resolved.lock().unwrap(),
        vec![exact.clone(), exact.clone()]
    );
    assert_eq!(*counts.executed.lock().unwrap(), vec![exact.clone(), exact]);
}

struct MismatchedResolver(Arc<Counts>);
impl PluginResolver for MismatchedResolver {
    fn resolve(&self, _: &AuthorizedPluginTarget) -> Result<PluginAction, PluginError> {
        self.0.resolver.fetch_add(1, Ordering::SeqCst);
        Ok(PluginAction {
            target: target("wrong", "wrong"),
        })
    }
}

#[tokio::test]
async fn resolver_must_return_exact_target_before_executor_call() {
    let counts = Arc::new(Counts::default());
    let mut worker = worker(&counts);
    worker.actions.push(action("pkg/read", "1", "A"));
    worker.resolver = Some(Arc::new(MismatchedResolver(counts.clone())));
    let exact = target("1", "A");
    assert_eq!(
        worker
            .execute_plugin(&claims(Some(&exact)), &request())
            .await,
        Err(FailureKind::PolicyBlocked)
    );
    assert_eq!(counts.resolver.load(Ordering::SeqCst), 1);
    assert_eq!(counts.executor.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn direct_commitment_mismatch_is_blocked_before_adapter_calls() {
    let counts = Arc::new(Counts::default());
    let mut worker = worker(&counts);
    worker.actions.push(action("pkg/read", "1", "A"));
    let claim = PluginClaims {
        plugin_id: "pkg/read",
        preflight_target: None,
        version: Some("2"),
        integrity_digest: Some("A"),
        placed_workflow: false,
    };
    assert_eq!(
        worker.execute_plugin(&claim, &request()).await,
        Err(FailureKind::PolicyBlocked)
    );
    assert_no_calls(&counts);
}

struct TokenExecutor;
impl PluginExecutor for TokenExecutor {
    fn execute<'a>(
        &'a self,
        _: &'a AuthorizedPluginTarget,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async {
            Ok(NodeOutcome {
                output: serde_json::json!({"nested": {"runtime_finalization_token": "secret"}}),
            })
        })
    }
}

#[tokio::test]
async fn empty_allowlist_and_all_privileged_aliases_are_blocked() {
    let counts = Arc::new(Counts::default());
    let mut worker = worker(&counts);
    worker.actions.push(action("pkg/read", "1", "A"));
    worker.allowed_plugins.clear();
    assert_eq!(
        worker
            .execute_plugin(&claims(Some(&target("1", "A"))), &request())
            .await,
        Err(FailureKind::PolicyBlocked)
    );
    for name in ["git-commit", "git-push", "workflow-create-register-run"] {
        let id = PluginId::new(format!("noko/{name}")).unwrap();
        worker.allowed_plugins.insert(id.clone());
        worker.catalog.allowed.insert(id);
        for prefix in ["noko", "vemna", "riela"] {
            let alias = format!("{prefix}/{name}");
            let claim = PluginClaims {
                plugin_id: &alias,
                preflight_target: None,
                version: None,
                integrity_digest: None,
                placed_workflow: false,
            };
            assert_eq!(
                worker.execute_plugin(&claim, &request()).await,
                Err(FailureKind::PolicyBlocked)
            );
        }
    }
    assert_no_calls(&counts);
}

#[tokio::test]
async fn nested_finalization_token_is_blocked_after_plugin_execution() {
    let counts = Arc::new(Counts::default());
    let mut worker = worker(&counts);
    worker.actions.push(action("pkg/read", "1", "A"));
    worker.executor = Some(Arc::new(TokenExecutor));
    assert_eq!(
        worker
            .execute_plugin(&claims(Some(&target("1", "A"))), &request())
            .await,
        Err(FailureKind::PolicyBlocked)
    );
}
