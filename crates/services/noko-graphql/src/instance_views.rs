//! Host-supplied workflow instance projections and mutations.
use crate::session_views::{SessionViewError, check_view_access, map_view_error};
use async_graphql::{Context, Json, Object};
use serde_json::{Value, json};
use std::sync::Arc;

/// Instance operation to execute against the host's instance store.
#[derive(Clone, Copy, Debug)]
pub enum InstanceViewAction {
    List,
    Show,
    Create,
    Update,
    Delete,
}
/// Implementation supplied by the host.
pub trait InstanceViewSource: Send + Sync + 'static {
    fn view(&self, action: InstanceViewAction, input: Value) -> Result<Value, SessionViewError>;
}
/// Request-scoped host source.
pub struct InstanceViewProvider(pub Arc<dyn InstanceViewSource>);
pub(crate) struct InstanceViewQuery;
pub(crate) struct InstanceViewMutation;
fn run(
    ctx: &Context<'_>,
    action: InstanceViewAction,
    input: Value,
    scope: crate::Scope,
) -> async_graphql::Result<Json<Value>> {
    check_view_access(ctx, scope)?;
    if matches!(
        action,
        InstanceViewAction::Create | InstanceViewAction::Update
    ) && let Some(env) = input
        .get("configuration")
        .and_then(|configuration| configuration.get("environmentVariables"))
        .and_then(Value::as_object)
        && env.keys().any(|key| {
            !key.bytes()
                .next()
                .is_some_and(|byte| byte.is_ascii_alphabetic() || byte == b'_')
                || !key
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_')
        })
    {
        return Err(map_view_error(SessionViewError {
            code: "invalid_input".into(),
            message: "invalid environment name".into(),
        }));
    }
    ctx.data::<InstanceViewProvider>()?
        .0
        .view(action, input)
        .map(Json)
        .map_err(map_view_error)
}
#[Object]
impl InstanceViewQuery {
    async fn workflow_instances(
        &self,
        ctx: &Context<'_>,
        scope: Option<String>,
        workflow: Option<String>,
        workflow_scope: Option<String>,
    ) -> async_graphql::Result<Json<Value>> {
        run(
            ctx,
            InstanceViewAction::List,
            json!({"scope":scope,"workflow":workflow,"workflowScope":workflow_scope}),
            crate::Scope::Read,
        )
    }
    async fn workflow_instance(
        &self,
        ctx: &Context<'_>,
        identity: String,
        scope: Option<String>,
        workflow_scope: Option<String>,
    ) -> async_graphql::Result<Json<Value>> {
        run(
            ctx,
            InstanceViewAction::Show,
            json!({"identity":identity,"scope":scope,"workflowScope":workflow_scope}),
            crate::Scope::Read,
        )
    }
}
#[Object]
impl InstanceViewMutation {
    async fn create_workflow_instance(
        &self,
        ctx: &Context<'_>,
        input: Json<Value>,
    ) -> async_graphql::Result<Json<Value>> {
        run(
            ctx,
            InstanceViewAction::Create,
            input.0,
            crate::Scope::Operate,
        )
    }
    async fn update_workflow_instance(
        &self,
        ctx: &Context<'_>,
        input: Json<Value>,
    ) -> async_graphql::Result<Json<Value>> {
        run(
            ctx,
            InstanceViewAction::Update,
            input.0,
            crate::Scope::Operate,
        )
    }
    async fn delete_workflow_instance(
        &self,
        ctx: &Context<'_>,
        identity: String,
        scope: Option<String>,
        workflow_scope: Option<String>,
    ) -> async_graphql::Result<Json<Value>> {
        run(
            ctx,
            InstanceViewAction::Delete,
            json!({"identity":identity,"scope":scope,"workflowScope":workflow_scope}),
            crate::Scope::Operate,
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Scope, execution::ExecutionPrincipal};
    use async_graphql::{EmptySubscription, Request, Schema};
    struct Source;
    impl InstanceViewSource for Source {
        fn view(
            &self,
            action: InstanceViewAction,
            input: Value,
        ) -> Result<Value, SessionViewError> {
            Ok(json!({"action": format!("{action:?}"), "input": input}))
        }
    }
    #[tokio::test]
    async fn all_instance_resolvers_dispatch_and_mutations_deny_read_scope() {
        let schema = Schema::new(InstanceViewQuery, InstanceViewMutation, EmptySubscription);
        for (query, field, expected) in [
            ("{ workflowInstances }", "workflowInstances", "List"),
            (
                "{ workflowInstance(identity: \"a\") }",
                "workflowInstance",
                "Show",
            ),
            (
                "mutation { createWorkflowInstance(input: {}) }",
                "createWorkflowInstance",
                "Create",
            ),
            (
                "mutation { updateWorkflowInstance(input: {}) }",
                "updateWorkflowInstance",
                "Update",
            ),
            (
                "mutation { deleteWorkflowInstance(identity: \"a\") }",
                "deleteWorkflowInstance",
                "Delete",
            ),
        ] {
            let request = Request::new(query)
                .data(ExecutionPrincipal::for_test("owner", Scope::Operate, true))
                .data(InstanceViewProvider(Arc::new(Source)));
            let result = schema.execute(request).await;
            assert!(result.errors.is_empty(), "{:?}", result.errors);
            assert_eq!(result.data.into_json().unwrap()[field]["action"], expected);
            if query.starts_with("mutation") {
                let request = Request::new(query)
                    .data(ExecutionPrincipal::for_test("owner", Scope::Read, true))
                    .data(InstanceViewProvider(Arc::new(Source)));
                assert!(!schema.execute(request).await.errors.is_empty(), "{field}");
            }
        }
    }

    #[tokio::test]
    async fn instance_mutations_validate_environment_names_before_dispatch() {
        let schema = Schema::new(InstanceViewQuery, InstanceViewMutation, EmptySubscription);
        for field in ["createWorkflowInstance", "updateWorkflowInstance"] {
            for (name, valid) in [
                ("GOOD_NAME_1", true),
                ("_NAME", true),
                ("1FOO", false),
                ("", false),
                ("BAD=NAME", false),
                ("BAD-NAME", false),
                ("é", false),
            ] {
                let query = format!("mutation($input: JSON!) {{ {field}(input: $input) }}");
                let request = Request::new(query)
                    .variables(async_graphql::Variables::from_json(json!({"input": {"configuration": {"environmentVariables": {(name): "value"}}}})))
                    .data(ExecutionPrincipal::for_test("owner", Scope::Operate, true))
                    .data(InstanceViewProvider(Arc::new(Source)));
                let result = schema.execute(request).await;
                assert_eq!(
                    result.errors.is_empty(),
                    valid,
                    "{field} {name:?}: {:?}",
                    result.errors
                );
                if !valid {
                    assert_eq!(result.errors[0].message, "invalid environment name");
                }
            }
        }
    }
}
