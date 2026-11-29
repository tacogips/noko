use noko_acp::wire::RequestId;
use noko_ai_agents::{
    core::{PermissionDecision, PermissionMode, PermissionPrompt},
    driver::codex::approvals::ApprovalDispatcher,
    executor::{BoxFuture, ClientHandle},
};
use serde_json::json;
use std::{
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;

struct Client {
    entered: AtomicUsize,
    release: Notify,
    choice: &'static str,
}
impl ClientHandle for Client {
    fn request_permission(
        &self,
        _: CancellationToken,
        _: PermissionPrompt,
    ) -> BoxFuture<'_, PermissionDecision> {
        Box::pin(async move {
            self.entered.fetch_add(1, Ordering::SeqCst);
            self.release.notified().await;
            PermissionDecision::Selected(self.choice.into())
        })
    }
}
fn client(choice: &'static str) -> Arc<Client> {
    Arc::new(Client {
        entered: AtomicUsize::new(0),
        release: Notify::new(),
        choice,
    })
}

#[tokio::test]
async fn concurrent_approvals_resolve_one_without_accepting_it() {
    let dispatcher = ApprovalDispatcher::default();
    let client = client("allow");
    let first = dispatcher
        .dispatch(
            RequestId::Int(1),
            "item/commandExecution/requestApproval",
            json!({}),
            PermissionMode::Ask,
            client.clone(),
            CancellationToken::new(),
        )
        .unwrap();
    let second = dispatcher
        .dispatch(
            RequestId::Int(2),
            "item/fileChange/requestApproval",
            json!({}),
            PermissionMode::Ask,
            client.clone(),
            CancellationToken::new(),
        )
        .unwrap();
    let first = tokio::spawn(first);
    let second = tokio::spawn(second);
    tokio::time::timeout(Duration::from_secs(2), async {
        while client.entered.load(Ordering::SeqCst) < 2 {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    dispatcher.resolved(&RequestId::Int(1));
    assert_eq!(first.await.unwrap().unwrap()["decision"], "denied");
    client.release.notify_waiters();
    assert_eq!(second.await.unwrap().unwrap()["decision"], "accept");
}

#[tokio::test]
async fn unknown_choices_and_none_never_accept() {
    let dispatcher = ApprovalDispatcher::default();
    let denied = client("unknown");
    let future = dispatcher
        .dispatch(
            RequestId::Int(3),
            "item/permissions/requestApproval",
            json!({}),
            PermissionMode::Ask,
            denied.clone(),
            CancellationToken::new(),
        )
        .unwrap();
    let task = tokio::spawn(future);
    while denied.entered.load(Ordering::SeqCst) == 0 {
        tokio::task::yield_now().await;
    }
    denied.release.notify_waiters();
    assert_eq!(task.await.unwrap().unwrap()["strictAutoReview"], true);
    let no_prompt = client("allow");
    let value = dispatcher
        .dispatch(
            RequestId::Int(4),
            "execCommandApproval",
            json!({}),
            PermissionMode::None,
            no_prompt.clone(),
            CancellationToken::new(),
        )
        .unwrap()
        .await
        .unwrap();
    assert_eq!(value["decision"], "denied");
    assert_eq!(no_prompt.entered.load(Ordering::SeqCst), 0);
    assert!(
        dispatcher
            .dispatch(
                RequestId::Int(5),
                "unknown",
                json!({}),
                PermissionMode::Ask,
                no_prompt,
                CancellationToken::new()
            )
            .is_none()
    );
}

#[tokio::test]
async fn elicitation_prompts_only_for_matching_form() {
    let dispatcher = ApprovalDispatcher::default();
    let c = client("allow");
    let value = dispatcher
        .dispatch(
            RequestId::Int(6),
            "mcpServer/elicitation/request",
            json!({"mode":"url"}),
            PermissionMode::Ask,
            c.clone(),
            CancellationToken::new(),
        )
        .unwrap()
        .await
        .unwrap();
    assert_eq!(value["action"], "decline");
    assert_eq!(c.entered.load(Ordering::SeqCst), 0);
    let future = dispatcher
        .dispatch(
            RequestId::Int(7),
            "mcpServer/elicitation/request",
            json!({"mode":"form", "_meta":{"codex_approval_kind":"mcp_tool_call"}, "requestedSchema":{"type":"object", "properties":{}}}),
            PermissionMode::Ask,
            c.clone(),
            CancellationToken::new(),
        )
        .unwrap();
    let task = tokio::spawn(future);
    while c.entered.load(Ordering::SeqCst) == 0 {
        tokio::task::yield_now().await;
    }
    c.release.notify_waiters();
    assert_eq!(task.await.unwrap().unwrap()["action"], "accept");
}

#[tokio::test]
async fn elicitation_declines_when_empty_content_is_not_proven_valid() {
    let dispatcher = ApprovalDispatcher::default();
    let schemas = [
        serde_json::Value::Null,
        json!({"type":"object", "properties":{"approval":{"type":"boolean"}}, "required":["approval"]}),
        json!({"type":"object", "minProperties":1}),
        json!({"type":"object", "not":{}}),
    ];
    for (index, schema) in schemas.into_iter().enumerate() {
        let c = client("allow");
        let future = dispatcher.dispatch(
            RequestId::Int(20 + index as i64),
            "mcpServer/elicitation/request",
            json!({"mode":"form", "_meta":{"codex_approval_kind":"mcp_tool_call"}, "requestedSchema":schema}),
            PermissionMode::Ask,
            c.clone(), CancellationToken::new(),
        ).unwrap();
        let task = tokio::spawn(future);
        tokio::time::timeout(Duration::from_secs(2), async {
            while c.entered.load(Ordering::SeqCst) == 0 {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        c.release.notify_waiters();
        assert_eq!(task.await.unwrap().unwrap()["action"], "decline");
    }
}

struct ImmediateClient {
    entered: AtomicUsize,
}
impl ClientHandle for ImmediateClient {
    fn request_permission(
        &self,
        _: CancellationToken,
        _: PermissionPrompt,
    ) -> BoxFuture<'_, PermissionDecision> {
        Box::pin(async move {
            self.entered.fetch_add(1, Ordering::SeqCst);
            PermissionDecision::Selected("allow".into())
        })
    }
}

#[tokio::test]
async fn every_approval_method_obeys_mode_and_cancellation() {
    let methods = [
        (
            "item/commandExecution/requestApproval",
            json!({"decision":"accept"}),
            json!({"decision":"denied"}),
            true,
        ),
        (
            "item/fileChange/requestApproval",
            json!({"decision":"accept"}),
            json!({"decision":"denied"}),
            true,
        ),
        (
            "execCommandApproval",
            json!({"decision":"approved"}),
            json!({"decision":"denied"}),
            true,
        ),
        (
            "applyPatchApproval",
            json!({"decision":"approved"}),
            json!({"decision":"denied"}),
            true,
        ),
        (
            "item/permissions/requestApproval",
            json!({"permissions":{}}),
            json!({"permissions":{},"strictAutoReview":true}),
            true,
        ),
        (
            "item/tool/requestUserInput",
            json!({"answers":{}}),
            json!({"answers":{}}),
            false,
        ),
        (
            "item/tool/call",
            json!({"success":false,"contentItems":[]}),
            json!({"success":false,"contentItems":[]}),
            false,
        ),
    ];
    for (index, (method, allowed, denied, prompts)) in methods.into_iter().enumerate() {
        for (mode, cancelled) in [
            (PermissionMode::Ask, false),
            (PermissionMode::None, false),
            (PermissionMode::Ask, true),
        ] {
            let dispatcher = ApprovalDispatcher::default();
            let client = Arc::new(ImmediateClient {
                entered: AtomicUsize::new(0),
            });
            let token = CancellationToken::new();
            if cancelled {
                token.cancel();
            }
            let response = dispatcher
                .dispatch(
                    RequestId::Int(index as i64),
                    method,
                    json!({}),
                    mode,
                    client.clone(),
                    token,
                )
                .unwrap()
                .await
                .unwrap();
            let expect_prompt = prompts && mode == PermissionMode::Ask && !cancelled;
            assert_eq!(
                response,
                if expect_prompt {
                    allowed.clone()
                } else {
                    denied.clone()
                },
                "{method}"
            );
            assert_eq!(
                client.entered.load(Ordering::SeqCst),
                usize::from(expect_prompt),
                "{method}"
            );
        }
    }
}
