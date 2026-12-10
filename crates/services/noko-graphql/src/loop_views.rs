//! Host-supplied loop evidence projections.
use crate::session_views::{SessionViewError, ViewScope, check_view_access, map_view_error};
use async_graphql::{Context, Json, Object};
use serde_json::{Value, json};
use std::sync::Arc;

/// Loop projection to execute against the host's session store.
#[derive(Clone, Copy, Debug)]
pub enum LoopViewAction {
    Evidence,
    Sessions,
    WorkflowStats,
    EvidenceDiff,
}
/// Implementation supplied by the host.
pub trait LoopViewSource: Send + Sync + 'static {
    fn view(
        &self,
        scope: &ViewScope,
        action: LoopViewAction,
        input: Value,
    ) -> Result<Value, SessionViewError>;
}
/// Request-scoped host source.
pub struct LoopViewProvider(pub Arc<dyn LoopViewSource>);
pub(crate) struct LoopViewQuery;
fn run(
    ctx: &Context<'_>,
    action: LoopViewAction,
    input: Value,
) -> async_graphql::Result<Json<Value>> {
    let scope = check_view_access(ctx, crate::Scope::Read)?;
    ctx.data::<LoopViewProvider>()?
        .0
        .view(&scope, action, input)
        .map(Json)
        .map_err(map_view_error)
}
#[Object]
impl LoopViewQuery {
    async fn loop_evidence(
        &self,
        ctx: &Context<'_>,
        session_id: String,
    ) -> async_graphql::Result<Json<Value>> {
        run(
            ctx,
            LoopViewAction::Evidence,
            json!({"sessionId": session_id}),
        )
    }
    async fn loop_sessions(
        &self,
        ctx: &Context<'_>,
        workflow: Option<String>,
        status: Option<String>,
        gate_decision: Option<String>,
        limit: Option<i32>,
    ) -> async_graphql::Result<Json<Value>> {
        run(
            ctx,
            LoopViewAction::Sessions,
            json!({"workflow":workflow,"status":status,"gateDecision":gate_decision,"limit":limit}),
        )
    }
    async fn loop_workflow_stats(
        &self,
        ctx: &Context<'_>,
        workflow: Option<String>,
        status: Option<String>,
        gate_decision: Option<String>,
        limit: Option<i32>,
    ) -> async_graphql::Result<Json<Value>> {
        run(
            ctx,
            LoopViewAction::WorkflowStats,
            json!({"workflow":workflow,"status":status,"gateDecision":gate_decision,"limit":limit}),
        )
    }
    async fn loop_evidence_diff(
        &self,
        ctx: &Context<'_>,
        session_id: String,
        baseline_session_id: String,
    ) -> async_graphql::Result<Json<Value>> {
        run(
            ctx,
            LoopViewAction::EvidenceDiff,
            json!({"sessionId":session_id,"baselineSessionId":baseline_session_id}),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Scope, execution::ExecutionPrincipal};
    use async_graphql::{EmptyMutation, EmptySubscription, Request, Schema};
    struct Source;
    impl LoopViewSource for Source {
        fn view(
            &self,
            scope: &ViewScope,
            action: LoopViewAction,
            input: Value,
        ) -> Result<Value, SessionViewError> {
            Ok(
                json!({"action": format!("{action:?}"), "input": input, "owner": scope.owner, "all": scope.allow_all_owners}),
            )
        }
    }
    #[tokio::test]
    async fn viewer_scope_is_forwarded_to_loop_provider() {
        let schema = Schema::new(LoopViewQuery, EmptyMutation, EmptySubscription);
        for (scope, local, all) in [
            (Scope::Read, false, false),
            (Scope::Operate, false, false),
            (Scope::Admin, false, true),
            (Scope::Read, true, true),
        ] {
            let result = schema
                .execute(
                    Request::new("{ loopSessions }")
                        .data(ExecutionPrincipal::for_test("viewer", scope, local))
                        .data(crate::operator::OperatorAuthentication(true))
                        .data(LoopViewProvider(Arc::new(Source))),
                )
                .await;
            assert!(result.errors.is_empty(), "{:?}", result.errors);
            let json = result.data.into_json().unwrap();
            assert_eq!(json["loopSessions"]["owner"], "viewer");
            assert_eq!(json["loopSessions"]["all"], all);
        }
    }
    #[tokio::test]
    async fn all_loop_resolvers_dispatch() {
        let schema = Schema::new(LoopViewQuery, EmptyMutation, EmptySubscription);
        for (query, field, expected) in [
            (
                "{ loopEvidence(sessionId: \"s\") }",
                "loopEvidence",
                "Evidence",
            ),
            ("{ loopSessions }", "loopSessions", "Sessions"),
            (
                "{ loopWorkflowStats }",
                "loopWorkflowStats",
                "WorkflowStats",
            ),
            (
                "{ loopEvidenceDiff(sessionId: \"s\", baselineSessionId: \"b\") }",
                "loopEvidenceDiff",
                "EvidenceDiff",
            ),
        ] {
            let request = Request::new(query)
                .data(ExecutionPrincipal::for_test("owner", Scope::Read, true))
                .data(LoopViewProvider(Arc::new(Source)));
            let result = schema.execute(request).await;
            assert!(result.errors.is_empty(), "{:?}", result.errors);
            assert_eq!(result.data.into_json().unwrap()[field]["action"], expected);
        }
    }
}
