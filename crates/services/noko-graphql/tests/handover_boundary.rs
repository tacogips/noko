//! Executable handover boundary fixture independent of the shared host schema.

use async_graphql::{EmptySubscription, Request, Schema, Variables, async_trait::async_trait};
use serde_json::json;
use std::sync::{
    Arc,
    atomic::{AtomicUsize, Ordering},
};

use noko_graphql::{handover::*, registry::RegistryPrincipal};

#[derive(Default)]
struct Provider(AtomicUsize);
#[async_trait]
impl TaskHandoverProvider for Provider {
    async fn task_handover(
        &self,
        _: &RegistryPrincipal,
        _: String,
        _: Option<String>,
    ) -> Result<Option<HandoverPacket>, HandoverErrorCode> {
        Err(HandoverErrorCode::NotFound)
    }
    async fn tasks_awaiting_handover(
        &self,
        _: &RegistryPrincipal,
        _: Option<Vec<String>>,
    ) -> Result<Vec<TaskHandoverSummary>, HandoverErrorCode> {
        Ok(vec![])
    }
    async fn request_task_handover(
        &self,
        _: &RegistryPrincipal,
        _: RequestTaskHandoverInput,
    ) -> Result<TaskHandoverMutationPayload, HandoverErrorCode> {
        Err(HandoverErrorCode::Conflict)
    }
    async fn answer_task(
        &self,
        _: &RegistryPrincipal,
        _: AnswerTaskInput,
    ) -> Result<TaskHandoverMutationPayload, HandoverErrorCode> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Ok(TaskHandoverMutationPayload::default())
    }
    async fn takeover_task(
        &self,
        _: &RegistryPrincipal,
        _: TakeoverTaskInput,
    ) -> Result<TakeoverTaskPayload, HandoverErrorCode> {
        Err(HandoverErrorCode::Unauthorized)
    }
    async fn heartbeat_attempt(
        &self,
        _: &RegistryPrincipal,
        _: String,
        _: String,
    ) -> Result<LeaseStatePayload, HandoverErrorCode> {
        Err(HandoverErrorCode::Internal)
    }
    async fn report_attempt(
        &self,
        _: &RegistryPrincipal,
        _: ReportAttemptInput,
    ) -> Result<ReportAttemptPayload, HandoverErrorCode> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Ok(ReportAttemptPayload::default())
    }
}

fn actor(trusted: bool) -> RegistryPrincipal {
    RegistryPrincipal {
        id: "actor".into(),
        locally_trusted: trusted,
        authoring: false,
    }
}

#[tokio::test]
async fn report_limit_and_auth_are_enforced_before_effects() {
    let provider = Arc::new(Provider::default());
    let schema = Schema::build(
        HandoverQuery(provider.clone()),
        HandoverMutation(provider.clone()),
        EmptySubscription,
    )
    .finish();
    let query = "mutation($input: ReportAttemptInput!) { reportAttempt(input: $input) { errors { code } } }";
    let run = |size, trusted| {
        Request::new(query).variables(Variables::from_json(json!({"input": {"attemptId":"attempt", "token":"synthetic", "snapshot":{"text":"x".repeat(size)}, "deliverables":[]}}))).data(actor(trusted))
    };
    let accepted = schema.execute(run(4 * 1024 * 1024 - 128, true)).await;
    assert!(accepted.errors.is_empty(), "{:?}", accepted.errors);
    assert_eq!(
        accepted.data.into_json().unwrap()["reportAttempt"]["errors"],
        json!([])
    );
    assert_eq!(provider.0.load(Ordering::SeqCst), 1);
    let denied = schema.execute(run(4 * 1024 * 1024, true)).await;
    assert_eq!(
        denied.data.into_json().unwrap()["reportAttempt"]["errors"][0]["code"],
        "invalid_input"
    );
    let unauthorized = schema.execute(Request::new(query).variables(Variables::from_json(json!({"input": {"attemptId":"attempt", "token":"synthetic", "snapshot":{}, "deliverables":[]}})))).await;
    assert_eq!(
        unauthorized.data.into_json().unwrap()["reportAttempt"]["errors"][0]["code"],
        "unauthorized"
    );
    assert_eq!(provider.0.load(Ordering::SeqCst), 1);
    let remote = schema.execute(run(10, false)).await;
    assert_eq!(
        remote.data.into_json().unwrap()["reportAttempt"]["errors"],
        json!([])
    );
    assert_eq!(provider.0.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn actor_spoof_is_rejected_and_domain_errors_are_normalized() {
    let provider = Arc::new(Provider::default());
    let schema = Schema::build(
        HandoverQuery(provider.clone()),
        HandoverMutation(provider.clone()),
        EmptySubscription,
    )
    .finish();
    let query = "mutation { answerTask(input: { taskId: \"t\", questionId: \"q\", answer: {}, principal: \"other\" }) { errors { code } } }";
    let response = schema.execute(Request::new(query).data(actor(true))).await;
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    assert_eq!(
        response.data.into_json().unwrap()["answerTask"]["errors"][0]["code"],
        "unauthorized"
    );
    assert_eq!(provider.0.load(Ordering::SeqCst), 0);
    let response = schema
        .execute(
            Request::new("{ taskHandover(taskId: \"t\") { errors { code } } }").data(actor(true)),
        )
        .await;
    assert_eq!(
        response.data.into_json().unwrap()["taskHandover"]["errors"][0]["code"],
        "not_found"
    );
}
