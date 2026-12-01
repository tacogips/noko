use super::*;
use noko_plugin::{invocation::ScopeSet, manifest::Platform};
use noko_session::{
    ExecutionId, GitAttemptRecord, GitAttemptRequest, GitRoute, PluginDispatchContext,
    PluginExecutionIdentity, SessionId,
};
use noko_workflow::model::{PluginId, StepId};
use std::sync::atomic::{AtomicUsize, Ordering};
use tokio_util::sync::CancellationToken;

struct Probe(AtomicUsize);
impl GitCommitPort for Probe {
    fn capability_digest(&self, _base: &str) -> Result<String, AdapterError> {
        Ok("a".repeat(64))
    }
    fn finalize<'a>(
        &'a self,
        _: &'a PluginExecutionRequest,
        _: PluginAuthoredContext<'a>,
        _: PluginDispatchContext<'a>,
        _: &'a GitAttemptRecord,
    ) -> AdapterFuture<'a, noko_session::GitFinalizeOutcome> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Box::pin(async { Err(AdapterError("unexpected dispatch".into())) })
    }
}
impl GitTransportPort for Probe {
    fn capability_digest(&self, _base: &str) -> Result<String, AdapterError> {
        Ok("c".repeat(64))
    }
    fn finalize<'a>(
        &'a self,
        _: &'a PluginExecutionRequest,
        _: PluginAuthoredContext<'a>,
        _: PluginDispatchContext<'a>,
        _: &'a GitAttemptRecord,
    ) -> AdapterFuture<'a, noko_session::GitFinalizeOutcome> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Box::pin(async { Err(AdapterError("transport reached".into())) })
    }
}
struct Unused;
impl BuiltinWorkflow for Unused {
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("unexpected builtin".into())) })
    }
}
impl WorkflowCommand for Unused {
    fn arguments(
        &self,
        _: &AuthorizedPluginTarget,
        _: &PluginExecutionRequest,
    ) -> Result<Vec<String>, AdapterError> {
        Err(AdapterError("unexpected command".into()))
    }
    fn output(
        &self,
        _: &AuthorizedPluginTarget,
        _: &[u8],
    ) -> Result<serde_json::Value, AdapterError> {
        Err(AdapterError("unexpected command".into()))
    }
}

#[tokio::test]
async fn git_port_rejects_forged_or_cancelled_reservations_before_dispatch() {
    let probe = Arc::new(Probe(AtomicUsize::new(0)));
    let workflow = WorkflowId::new("flow").unwrap();
    let step = StepId::new("step").unwrap();
    let session = SessionId::new("session").unwrap();
    let execution = ExecutionId::new("execution").unwrap();
    let identity = PluginExecutionIdentity {
        workflow_execution_id: session.clone(),
        step_execution_id: execution.clone(),
        attempt: std::num::NonZeroU32::new(1).unwrap(),
        predecessors: vec![],
    };
    let context = PluginDispatchContext {
        workflow_id: &workflow,
        step_id: &step,
        execution_identity: Some(&identity),
        fanout_join: None,
    };
    let mut record = GitAttemptRecord {
        binding: GitAttemptRequest {
            session_id: session,
            execution_id: execution,
            workflow_id: "flow".into(),
            step_id: "step".into(),
            node_id: "node".into(),
            route: GitRoute::Commit,
            capability_digest: "digest".into(),
        },
        chain_id: "chain".into(),
        ordinal: 1,
        predecessors: vec![],
        commit_predecessor: None,
    };
    let adapter = OwnedWorkflowPluginAdapter {
        workflow_id: workflow.clone(),
        stores: vec![],
        admission: PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None)
            .unwrap(),
        registry: PluginInvocationRegistry::new(),
        host: PluginLaunchHost {
            app_root: "/unused".into(),
            owner_home: "/unused".into(),
            worker_executable: "/unused".into(),
            api_url: None,
            build_runtime_parent: None,
            build_tools: Default::default(),
        },
        bindings: vec![],
        commands: Arc::new(Unused),
        builtins: Arc::new(Unused),
        git_commit: Some(probe.clone()),
        git_transport: Some(probe.clone()),
        caller_ceiling: ScopeSet::new([
            "noko/git-commit",
            "noko/git-push",
            "noko/git-publish-branch",
        ])
        .unwrap(),
        timeout: Duration::from_secs(1),
    };
    let target = AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/git-commit").unwrap(),
    };
    assert_eq!(
        adapter
            .git_capability_digest(&workflow, &target, &"b".repeat(64))
            .unwrap(),
        Some("a".repeat(64))
    );
    let push = AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/git-push").unwrap(),
    };
    assert_eq!(
        adapter
            .git_capability_digest(&workflow, &push, &"b".repeat(64))
            .unwrap(),
        Some("c".repeat(64))
    );
    assert!(
        adapter
            .git_capability_digest(&WorkflowId::new("other").unwrap(), &target, &"b".repeat(64))
            .is_err()
    );
    let request = PluginExecutionRequest {
        operation_id: "op".into(),
        input: serde_json::json!({}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    record.binding.step_id = "forged".into();
    assert_eq!(
        adapter
            .execute_git_finalization(
                &target,
                &request,
                PluginAuthoredContext::default(),
                context,
                &record
            )
            .await
            .unwrap()
            .disposition,
        noko_session::GitDisposition::NoEffect
    );
    record.binding.step_id = "step".into();
    record.ordinal = 2;
    assert_eq!(
        adapter
            .execute_git_finalization(
                &target,
                &request,
                PluginAuthoredContext::default(),
                context,
                &record
            )
            .await
            .unwrap()
            .disposition,
        noko_session::GitDisposition::NoEffect
    );
    record.ordinal = 1;
    record.binding.route = GitRoute::Push;
    assert_eq!(
        adapter
            .execute_git_finalization(
                &push,
                &request,
                PluginAuthoredContext::default(),
                context,
                &record
            )
            .await
            .unwrap()
            .disposition,
        noko_session::GitDisposition::NoEffect
    );
    record.commit_predecessor = Some(noko_session::GitCommitPredecessorReceipt {
        settlement_execution_id: ExecutionId::new("commit").unwrap(),
        settlement_step_id: "commit-step".into(),
        receipt: noko_session::GitFinalizationReceipt {
            route: GitRoute::Commit,
            journal_key: "key".into(),
            journal_digest: "a".repeat(64),
            operation_token: "private".into(),
            candidate: "b".repeat(40),
            branch: "refs/heads/task".into(),
            remote_ref: None,
            already_committed: false,
            binding_execution_id: Some(ExecutionId::new("commit").unwrap()),
        },
    });
    assert!(
        adapter
            .execute_git_finalization(
                &push,
                &request,
                PluginAuthoredContext::default(),
                context,
                &record
            )
            .await
            .is_err()
    );
    let publish = AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/git-publish-branch").unwrap(),
    };
    assert_eq!(
        adapter
            .execute_git_finalization(
                &publish,
                &request,
                PluginAuthoredContext::default(),
                context,
                &record
            )
            .await
            .unwrap()
            .disposition,
        noko_session::GitDisposition::NoEffect
    );
    record.binding.route = GitRoute::Publish;
    assert!(
        adapter
            .execute_git_finalization(
                &publish,
                &request,
                PluginAuthoredContext::default(),
                context,
                &record
            )
            .await
            .is_err()
    );
    record.binding.route = GitRoute::Commit;
    request.cancel.cancel();
    assert_eq!(
        adapter
            .execute_git_finalization(
                &target,
                &request,
                PluginAuthoredContext::default(),
                context,
                &record
            )
            .await
            .unwrap()
            .disposition,
        noko_session::GitDisposition::NoEffect
    );
    assert_eq!(probe.0.load(Ordering::SeqCst), 2);
}
