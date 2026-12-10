//! Local-owner session views, supplied by the CLI host through request data.
//!
//! These additive roots do not expose the local store to remote profiles. The
//! CLI is a trusted local operator and supplies the projection implementation.
use std::sync::Arc;

use async_graphql::{Context, ErrorExtensions, Json, Object};

use crate::{Scope, execution::ExecutionPrincipal};

/// CLI execution uses the same provider and scope checks as the server profile.
pub(crate) struct CliExecutionMutation(pub Arc<dyn crate::execution::ExecutionProvider>);

#[Object]
impl CliExecutionMutation {
    async fn execute_workflow(
        &self,
        ctx: &Context<'_>,
        input: crate::execution::ExecuteWorkflowInput,
        options: Option<crate::execution::ExecuteWorkflowOptionsInput>,
    ) -> async_graphql::Result<crate::execution::ExecuteWorkflowPayload> {
        crate::execution::execute_workflow_checked(self.0.as_ref(), ctx, input, options).await
    }
}

/// Session projection selected by the GraphQL root.
#[derive(Clone, Copy, Debug)]
pub enum SessionViewAction {
    WorkflowSession,
    SessionHealth,
    SessionProgress,
}

/// A non-sensitive error to surface through GraphQL extensions.
#[derive(Debug)]
pub struct SessionViewError {
    pub code: String,
    pub message: String,
}

/// Authenticated identity and host-wide viewing permission.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ViewScope {
    pub owner: String,
    pub allow_all_owners: bool,
}

/// Host-provided session projection for the local CLI.
pub trait SessionViewSource: Send + Sync + 'static {
    fn view(
        &self,
        scope: &ViewScope,
        action: SessionViewAction,
        session_id: &str,
        include_children: bool,
    ) -> Result<serde_json::Value, SessionViewError>;
}

/// Host-provided session list projection.
pub trait SessionListSource: Send + Sync + 'static {
    fn list(
        &self,
        scope: &ViewScope,
        input: serde_json::Value,
    ) -> Result<serde_json::Value, SessionViewError>;
}
/// Request-scoped session list source.
pub struct SessionListProvider(pub Arc<dyn SessionListSource>);

pub(crate) fn map_view_error(error: SessionViewError) -> async_graphql::Error {
    async_graphql::Error::new(error.message).extend_with(|_, ext| ext.set("code", error.code))
}

pub(crate) fn check_view_access(
    ctx: &Context<'_>,
    scope: Scope,
) -> async_graphql::Result<ViewScope> {
    let principal = ctx.data::<ExecutionPrincipal>()?;
    let authenticated = ctx
        .data_opt::<crate::operator::OperatorAuthentication>()
        .is_some_and(|a| a.0);
    if (!principal.locally_trusted() && !authenticated)
        || principal.id().trim().is_empty()
        || !principal.scope().allows(scope)
    {
        return Err(async_graphql::Error::new("scope_insufficient")
            .extend_with(|_, ext| ext.set("code", "scope_insufficient")));
    }
    Ok(ViewScope {
        owner: principal.id().to_owned(),
        allow_all_owners: principal.locally_trusted() || principal.scope().allows(Scope::Admin),
    })
}

/// Request-scoped local session source.
pub struct SessionViewProvider(pub Arc<dyn SessionViewSource>);

pub(crate) struct SessionViewQuery;

impl SessionViewQuery {
    fn view(
        ctx: &Context<'_>,
        action: SessionViewAction,
        session_id: &str,
        include_children: bool,
    ) -> async_graphql::Result<Json<serde_json::Value>> {
        let scope = check_view_access(ctx, Scope::Read)?;
        ctx.data::<SessionViewProvider>()?
            .0
            .view(&scope, action, session_id, include_children)
            .map(Json)
            .map_err(|error| {
                async_graphql::Error::new(error.message)
                    .extend_with(|_, ext| ext.set("code", error.code))
            })
    }
}

#[Object]
impl SessionViewQuery {
    async fn workflow_sessions(
        &self,
        ctx: &Context<'_>,
        workflow: Option<String>,
        status: Option<String>,
        limit: Option<i32>,
    ) -> async_graphql::Result<Json<serde_json::Value>> {
        let scope = check_view_access(ctx, Scope::Read)?;
        ctx.data::<SessionListProvider>()?
            .0
            .list(
                &scope,
                serde_json::json!({"workflow":workflow,"status":status,"limit":limit}),
            )
            .map(Json)
            .map_err(map_view_error)
    }

    async fn workflow_session(
        &self,
        ctx: &Context<'_>,
        session_id: String,
    ) -> async_graphql::Result<Json<serde_json::Value>> {
        Self::view(ctx, SessionViewAction::WorkflowSession, &session_id, false)
    }

    async fn session_health(
        &self,
        ctx: &Context<'_>,
        session_id: String,
    ) -> async_graphql::Result<Json<serde_json::Value>> {
        Self::view(ctx, SessionViewAction::SessionHealth, &session_id, false)
    }

    async fn session_progress(
        &self,
        ctx: &Context<'_>,
        session_id: String,
        #[graphql(default)] include_children: bool,
    ) -> async_graphql::Result<Json<serde_json::Value>> {
        Self::view(
            ctx,
            SessionViewAction::SessionProgress,
            &session_id,
            include_children,
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use async_graphql::{EmptyMutation, EmptySubscription, Request, Schema};

    struct Source;
    impl SessionViewSource for Source {
        fn view(
            &self,
            scope: &ViewScope,
            action: SessionViewAction,
            session_id: &str,
            include_children: bool,
        ) -> Result<serde_json::Value, SessionViewError> {
            if session_id == "missing" {
                return Err(SessionViewError {
                    code: "SESSION_NOT_FOUND".into(),
                    message: "Session not found".into(),
                });
            }
            Ok(
                serde_json::json!({"action": format!("{action:?}"), "children": include_children, "owner": scope.owner, "all": scope.allow_all_owners}),
            )
        }
    }

    struct ListSource;
    impl SessionListSource for ListSource {
        fn list(
            &self,
            scope: &ViewScope,
            input: serde_json::Value,
        ) -> Result<serde_json::Value, SessionViewError> {
            Ok(
                serde_json::json!({"input": input, "owner": scope.owner, "all": scope.allow_all_owners}),
            )
        }
    }

    #[tokio::test]
    async fn viewer_scope_is_forwarded_to_session_providers() {
        let schema = Schema::new(SessionViewQuery, EmptyMutation, EmptySubscription);
        for (scope, local, all) in [
            (Scope::Read, false, false),
            (Scope::Operate, false, false),
            (Scope::Admin, false, true),
            (Scope::Read, true, true),
        ] {
            let result = schema
                .execute(
                    Request::new(r#"{ workflowSessions workflowSession(sessionId: "found") }"#)
                        .data(ExecutionPrincipal::for_test("viewer", scope, local))
                        .data(crate::operator::OperatorAuthentication(true))
                        .data(SessionViewProvider(Arc::new(Source)))
                        .data(SessionListProvider(Arc::new(ListSource))),
                )
                .await;
            assert!(result.errors.is_empty(), "{:?}", result.errors);
            let json = result.data.into_json().unwrap();
            for field in ["workflowSessions", "workflowSession"] {
                assert_eq!(json[field]["owner"], "viewer");
                assert_eq!(json[field]["all"], all);
            }
        }
    }

    #[tokio::test]
    async fn all_session_queries_dispatch() {
        let schema = Schema::new(SessionViewQuery, EmptyMutation, EmptySubscription);
        for (query, field) in [
            (
                r#"{ workflowSessions(workflow: "flow") }"#,
                "workflowSessions",
            ),
            (
                r#"{ workflowSession(sessionId: "found") }"#,
                "workflowSession",
            ),
            (r#"{ sessionHealth(sessionId: "found") }"#, "sessionHealth"),
            (
                r#"{ sessionProgress(sessionId: "found") }"#,
                "sessionProgress",
            ),
        ] {
            let result = schema
                .execute(
                    Request::new(query)
                        .data(ExecutionPrincipal::for_test("owner", Scope::Read, true))
                        .data(SessionViewProvider(Arc::new(Source)))
                        .data(SessionListProvider(Arc::new(ListSource))),
                )
                .await;
            assert!(result.errors.is_empty(), "{:?}", result.errors);
            assert!(result.data.into_json().unwrap()[field].is_object());
        }
    }

    #[tokio::test]
    async fn session_views_dispatch_and_propagate_errors() {
        let schema = Schema::new(SessionViewQuery, EmptyMutation, EmptySubscription);
        let request =
            Request::new(r#"{ sessionProgress(sessionId: "found", includeChildren: true) }"#)
                .data(ExecutionPrincipal::for_test("owner", Scope::Admin, true))
                .data(SessionViewProvider(Arc::new(Source)));
        let result = schema.execute(request).await;
        assert!(result.errors.is_empty());
        assert_eq!(
            result.data.into_json().unwrap()["sessionProgress"]["children"],
            true
        );

        let request = Request::new(r#"{ workflowSession(sessionId: "missing") }"#)
            .data(ExecutionPrincipal::for_test("owner", Scope::Admin, true))
            .data(SessionViewProvider(Arc::new(Source)));
        let result = schema.execute(request).await;
        assert_eq!(
            result.errors[0]
                .extensions
                .as_ref()
                .unwrap()
                .get("code")
                .unwrap()
                .to_string(),
            "\"SESSION_NOT_FOUND\""
        );
    }
}
