use super::*;

pub(super) fn check_inbound(
    overrides: &HostOverrides,
    definition: &WorkflowDefinition,
) -> Result<(), ExecutionRejection> {
    if overrides
        .inbound
        .as_ref()
        .is_some_and(|grant| grant.persona_router.is_none())
        && crate::composition::events_dispatch::requires_persona_router(definition)
    {
        return Err(ExecutionRejection {
            code: "PERSONA_ROUTER_UNAVAILABLE".into(),
            message: "no trusted persona-router grant".into(),
        });
    }
    Ok(())
}
