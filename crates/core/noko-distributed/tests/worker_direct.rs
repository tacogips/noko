use noko_distributed::{
    model::{JobRequest, NodeRequest},
    worker::{WorkerExecutor, WorkerNodeExecutor},
};
use noko_fsafe::Root;
use noko_session::{
    contracts::{
        AdapterFuture, NodeOutcome, PluginAction, PluginError, PluginExecutionRequest,
        PluginExecutor, PluginResolver,
    },
    model::FailureKind,
};
use noko_workflow::{
    model::{NodeKind, PluginId, SleepNode},
    placement::{Placement, PlacementTarget},
    plugin::AuthorizedPluginTarget,
};
use serde_json::{Value, json};
use std::sync::{
    Arc,
    atomic::{AtomicUsize, Ordering},
};
use tokio_util::sync::CancellationToken;

struct Nodes;
impl WorkerNodeExecutor for Nodes {
    fn execute_node<'a>(
        &'a self,
        _: &'a Root,
        request: &'a NodeRequest,
        _: CancellationToken,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            Ok(NodeOutcome {
                output: request.input.clone(),
            })
        })
    }
    fn execute_raw<'a>(
        &'a self,
        _: &'a Root,
        request: &'a Value,
        _: CancellationToken,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            Ok(NodeOutcome {
                output: request.clone(),
            })
        })
    }
}
struct Plugin(Arc<AtomicUsize>);
impl PluginResolver for Plugin {
    fn resolve(&self, target: &AuthorizedPluginTarget) -> Result<PluginAction, PluginError> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Ok(PluginAction {
            target: target.clone(),
        })
    }
}
impl PluginExecutor for Plugin {
    fn execute<'a>(
        &'a self,
        _: &'a AuthorizedPluginTarget,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Box::pin(async {
            Ok(NodeOutcome {
                output: json!("ok"),
            })
        })
    }
}

#[tokio::test]
async fn operator_adapter_executes_non_plugin_typed_and_raw_with_default_denial() {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path().canonicalize().unwrap();
    std::fs::create_dir(dir.join("work")).unwrap();
    let root = WorkerExecutor::open_workspace(&dir).unwrap();
    let typed = JobRequest::Typed(Box::new(NodeRequest {
        execution_key: "s/e".into(),
        placement: Placement {
            target: PlacementTarget::default(),
            workspace: "work".into(),
            exports: vec![],
        },
        node_kind: NodeKind::Sleep(SleepNode::default()),
        plugin_id: None,
        preflight_plugin_target: None,
        version: None,
        integrity_digest: None,
        input: json!("typed"),
        exports: vec![],
    }));
    let raw = JobRequest::Raw(json!({"work":"raw"}));
    let mut worker = WorkerExecutor::default();
    assert_eq!(
        worker
            .execute_job(&root, &typed, CancellationToken::new())
            .await,
        Err(FailureKind::PolicyBlocked)
    );
    assert_eq!(
        worker
            .execute_job(&root, &raw, CancellationToken::new())
            .await,
        Err(FailureKind::PolicyBlocked)
    );
    worker.node_executor = Some(Arc::new(Nodes));
    assert_eq!(
        worker
            .execute_job(&root, &typed, CancellationToken::new())
            .await
            .unwrap()
            .output,
        json!("typed")
    );
    let result = worker
        .execute_job(&root, &raw, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(result.output, json!({"work":"raw"}));
    assert!(result.artifacts.is_empty());
}

#[tokio::test]
async fn raw_plugin_claims_are_checked_before_resolver_and_executor() {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path().canonicalize().unwrap();
    std::fs::create_dir(dir.join("work")).unwrap();
    let root = WorkerExecutor::open_workspace(&dir).unwrap();
    let calls = Arc::new(AtomicUsize::new(0));
    let mut worker = WorkerExecutor::default();
    let id = PluginId::new("noko/read").unwrap();
    worker.allowed_plugins.insert(id.clone());
    worker.catalog.allowed.insert(id);
    worker.resolver = Some(Arc::new(Plugin(calls.clone())));
    worker.executor = Some(Arc::new(Plugin(calls.clone())));
    let mut raw = json!({"kind":"plugin", "pluginId":"vemna/read", "workspace":"work", "operationId":"one", "preflightPluginTarget":{"kind":"builtIn","canonicalId":"noko/other"}});
    assert_eq!(
        worker
            .execute_job(
                &root,
                &JobRequest::Raw(raw.clone()),
                CancellationToken::new()
            )
            .await,
        Err(FailureKind::PolicyBlocked)
    );
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    let mut unknown = raw.clone();
    unknown["claimedTarget"] = json!({"kind":"builtIn", "canonicalId":"noko/read"});
    assert_eq!(
        worker
            .execute_job(&root, &JobRequest::Raw(unknown), CancellationToken::new())
            .await,
        Err(FailureKind::PolicyBlocked)
    );
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    raw["preflightPluginTarget"]["canonicalId"] = json!("noko/read");
    let result = worker
        .execute_job(&root, &JobRequest::Raw(raw), CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(result.output, json!("ok"));
    assert!(result.artifacts.is_empty());
    assert_eq!(calls.load(Ordering::SeqCst), 2);
}
