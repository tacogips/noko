//! Invocation-specific host-provisioned inbound router authority.
use super::invalid;
use noko_adapter::workflow_plugin::{
    BuiltinWorkflow,
    persona_router::{PersonaRouterBuiltin, RouterGrant, RouterPersonaGrant},
};
use noko_graphql::execution::{ExecutionRejection, TrustedInboundEvent};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
};
use noko_workflow::model::WorkflowId;
use std::{
    collections::BTreeSet,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};

/// Host policy independently authorizing the caller, tenant, scope, and catalog personas.
#[derive(Clone, Debug)]
pub struct PersonaRouterAuthority {
    pub caller: String,
    pub tenant: String,
    pub scope: String,
    pub personas: BTreeSet<String>,
}

fn identifier(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 128
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
}

pub(super) fn bind(
    authority: Option<&PersonaRouterAuthority>,
    event: &TrustedInboundEvent,
    owner: &str,
    origin: &str,
    selected_origin: Option<&String>,
    workflow: &WorkflowId,
    fallback: Arc<dyn BuiltinWorkflow>,
) -> Result<Arc<dyn BuiltinWorkflow>, ExecutionRejection> {
    let authority = authority.ok_or_else(invalid)?;
    if selected_origin.map(String::as_str) != Some(origin)
        || event.origin != origin
        || &event.workflow_id != workflow
        || owner != event.caller
        || authority.caller != event.caller
        || authority.tenant != event.tenant
        || authority.scope != event.scope
        || !identifier(&event.receipt)
        || !(identifier(&event.caller) || event.caller == noko_workflow::LOCAL_OWNER)
        || !identifier(&event.tenant)
        || !identifier(&event.scope)
        || event.personas.is_empty()
        || event.personas.len() > 64
        || event
            .personas
            .iter()
            .any(|p| !authority.personas.contains(&p.id) || p.scope != event.scope)
    {
        return Err(invalid());
    }
    Ok(Arc::new(InboundRouter {
        workflow: workflow.clone(),
        event: event.clone(),
        fallback,
        used: AtomicBool::new(false),
    }))
}

struct InboundRouter {
    workflow: WorkflowId,
    event: TrustedInboundEvent,
    fallback: Arc<dyn BuiltinWorkflow>,
    used: AtomicBool,
}
impl BuiltinWorkflow for InboundRouter {
    fn execute<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if id == "noko/chat-persona-router" {
            return Box::pin(async {
                Err(AdapterError(
                    "invalid or unauthorized persona routing".into(),
                ))
            });
        }
        self.fallback.execute(id, request)
    }
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow: &'a WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if id != "noko/chat-persona-router" {
            return self
                .fallback
                .execute_for_workflow(id, request, authored, workflow);
        }
        Box::pin(async move {
            if workflow != &self.workflow || self.used.swap(true, Ordering::AcqRel) {
                return Err(AdapterError(
                    "invalid or unauthorized persona routing".into(),
                ));
            }
            let router = PersonaRouterBuiltin {
                grant: Some(RouterGrant {
                    workflow_id: self.workflow.clone(),
                    caller: self.event.caller.clone(),
                    operation_id: request.operation_id.clone(),
                    event_scope: self.event.scope.clone(),
                    event_text: self.event.text.clone(),
                    personas: self
                        .event
                        .personas
                        .iter()
                        .map(|p| RouterPersonaGrant {
                            id: p.id.clone(),
                            scope: p.scope.clone(),
                        })
                        .collect(),
                }),
                fallback: self.fallback.clone(),
            };
            router
                .execute_for_workflow(id, request, authored, workflow)
                .await
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_graphql::execution::TrustedInboundPersona;

    struct Fallback;

    impl BuiltinWorkflow for Fallback {
        fn execute<'a>(
            &'a self,
            _id: &'a str,
            _request: &'a PluginExecutionRequest,
        ) -> AdapterFuture<'a, NodeOutcome> {
            Box::pin(async { Err(AdapterError("unused fallback".into())) })
        }
    }

    #[test]
    fn bind_rejects_authority_for_another_event_scope() {
        let workflow = WorkflowId::new("workflow").unwrap();
        let origin = "origin".to_string();
        let authority = PersonaRouterAuthority {
            caller: "owner".into(),
            tenant: "tenant".into(),
            scope: "binding-a".into(),
            personas: ["alpha".into()].into(),
        };
        let mut event = TrustedInboundEvent {
            origin: origin.clone(),
            workflow_id: workflow.clone(),
            receipt: "receipt".into(),
            caller: "owner".into(),
            tenant: "tenant".into(),
            scope: "binding-a".into(),
            text: "hello".into(),
            reply: None,
            personas: vec![TrustedInboundPersona {
                id: "alpha".into(),
                scope: "binding-a".into(),
            }],
        };
        assert!(
            bind(
                Some(&authority),
                &event,
                "owner",
                &origin,
                Some(&origin),
                &workflow,
                Arc::new(Fallback)
            )
            .is_ok()
        );
        event.scope = "binding-b".into();
        event.personas[0].scope = "binding-b".into();
        assert!(
            bind(
                Some(&authority),
                &event,
                "owner",
                &origin,
                Some(&origin),
                &workflow,
                Arc::new(Fallback)
            )
            .is_err()
        );
    }
}
