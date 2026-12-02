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

/// Host-provided session projection for the local CLI.
pub trait SessionViewSource: Send + Sync + 'static {
    fn view(
        &self,
        action: SessionViewAction,
        session_id: &str,
        include_children: bool,
    ) -> Result<serde_json::Value, SessionViewError>;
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
        let principal = ctx.data::<ExecutionPrincipal>()?;
        if !principal.locally_trusted() || !principal.scope().allows(Scope::Read) {
            return Err(async_graphql::Error::new("scope_insufficient")
                .extend_with(|_, ext| ext.set("code", "scope_insufficient")));
        }
        ctx.data::<SessionViewProvider>()?
            .0
            .view(action, session_id, include_children)
            .map(Json)
            .map_err(|error| {
                async_graphql::Error::new(error.message)
                    .extend_with(|_, ext| ext.set("code", error.code))
            })
    }
}

#[Object]
impl SessionViewQuery {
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
            Ok(serde_json::json!({"action": format!("{action:?}"), "children": include_children}))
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
