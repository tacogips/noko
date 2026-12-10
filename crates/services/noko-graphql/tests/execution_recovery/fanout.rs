use super::staged_local_fanout;
use noko_runner::runner::execution::{FanoutPublication, PublishedStepRoute, StepPublication};
use noko_session::ExecutionId;
use noko_workflow::{
    fanout::FanoutDeclaration,
    model::{StepId, WorkflowId},
};

#[test]
fn recovery_selects_republished_local_and_external_fanout() {
    let execution = ExecutionId::new("execution").unwrap();
    let publication = StepPublication {
        route: PublishedStepRoute {
            next_step_id: Some(StepId::new("join").unwrap()),
            transition_label: None,
        },
        fanout: Some(FanoutPublication {
            declaration: FanoutDeclaration {
                group_id: Some("group".into()),
                ..Default::default()
            },
            target_step_id: StepId::new("entry").unwrap(),
            external: None,
            read_only: true,
            cross_workflow: false,
        }),
        ..Default::default()
    };
    let local = staged_local_fanout(publication.clone(), &execution).unwrap();
    assert_eq!(
        local,
        (
            execution.clone(),
            "group".into(),
            StepId::new("entry").unwrap(),
            Some(StepId::new("join").unwrap())
        )
    );
    let mut external = publication;
    external.fanout.as_mut().unwrap().external = Some(WorkflowId::new("other").unwrap());
    assert_eq!(staged_local_fanout(external, &execution), Some(local));
}
