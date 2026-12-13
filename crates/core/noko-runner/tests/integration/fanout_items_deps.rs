use std::collections::BTreeMap;

use noko_runner::runner::fanout::{
    WaveError,
    dependencies::{blocked, plan_graph, ready},
    local_child_initial, local_journal_wave, plan_wave,
    step_outputs::configure_local_wave,
};
use noko_session::{
    ExecutionId, ExecutionStatus, LocalFanoutDispatch, LocalFanoutReceipt, LocalFanoutStatus,
    LocalFanoutWave, SessionId, SessionSnapshot, SessionStatus, StepExecution, StoreError,
    dispatch_digest,
};
use noko_workflow::{
    fanout::{Branch, FanoutDeclaration, FanoutDependencies, FanoutError, FanoutFailurePolicy},
    model::{NodeId, StepId, WorkflowDefinition, WorkflowId},
    validate::{DefaultValidator, PluginCatalog, ValidationContext},
};
use serde_json::{Value, json};

fn declaration() -> FanoutDeclaration {
    FanoutDeclaration {
        group_id: Some("group".into()),
        items_from: Some("/items".into()),
        ..Default::default()
    }
}

fn dependent() -> FanoutDeclaration {
    FanoutDeclaration {
        dependencies: Some(FanoutDependencies {
            branch_id_from: "/id".into(),
            depends_on_from: "/after".into(),
            completed_branch_ids_from: Some("/done".into()),
        }),
        ..declaration()
    }
}

fn parent() -> SessionSnapshot {
    let id = SessionId::new("parent").unwrap();
    let now = chrono::Utc::now();
    SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: Some(StepId::new("src").unwrap()),
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({"existing":1}),
        recovery_lineage: None,
        metadata: json!({}),
    }
}

fn wave(parent: &SessionSnapshot, decl: &FanoutDeclaration, count: usize) -> LocalFanoutWave {
    let input = json!({"items":vec![0; count]});
    let plan = plan_wave(decl, &input, 256).unwrap();
    let step = StepId::new("join").unwrap();
    local_journal_wave(
        &plan,
        &parent.session_id,
        &ExecutionId::new("execution").unwrap(),
        &step,
        &step,
        &input,
    )
    .unwrap()
}

fn execution(id: &str, output: Value) -> StepExecution {
    let now = chrono::Utc::now();
    StepExecution {
        execution_id: ExecutionId::new(id).unwrap(),
        step_id: StepId::new("source").unwrap(),
        node_id: NodeId::new("node").unwrap(),
        attempt: 1,
        status: ExecutionStatus::Completed,
        failure_kind: None,
        failure_reason: None,
        input_snapshot: json!({}),
        accepted_output: Some(output),
        output_digest: None,
        started_at: now,
        completed_at: Some(now),
        tokens: 0,
        cost: 0,
        duration_ms: 0,
        backend: None,
        metadata: json!({}),
    }
}

#[test]
fn items_expand_to_branches() {
    let wave = plan_wave(&declaration(), &json!({"items":[1,2,3]}), 4).unwrap();
    assert_eq!(
        wave.branches
            .iter()
            .map(|b| (b.index, b.id.as_str(), &b.item))
            .collect::<Vec<_>>(),
        [
            (0, "0", &json!(1)),
            (1, "1", &json!(2)),
            (2, "2", &json!(3))
        ]
    );
    assert_eq!(wave.concurrency, 1);
}

#[test]
fn items_over_cap_rejected() {
    for explicit in [false, true] {
        for count in [256, 257] {
            let mut decl = declaration();
            if explicit {
                decl.branches = (0..count)
                    .map(|i| Branch {
                        id: format!("branch-{i}"),
                        depends_on: vec![],
                    })
                    .collect();
            }
            let result = plan_wave(&decl, &json!({"items":vec![0; count]}), 1);
            if count == 256 {
                assert_eq!(result.unwrap().branches.len(), 256);
            } else {
                assert!(matches!(result, Err(WaveError::InputBound)));
            }
        }
    }
    let mut decl = declaration();
    decl.branches = (0..257)
        .map(|i| Branch {
            id: format!("branch-{i}"),
            depends_on: vec![],
        })
        .collect();
    assert!(matches!(
        plan_wave(&decl, &json!({"items":[0]}), 1),
        Err(WaveError::InputBound)
    ));
}

#[test]
fn legacy_metadata_without_branch_id_rejected() {
    let parent = parent();
    let decl = declaration();
    let mut wave = wave(&parent, &decl, 1);
    wave.branches[0].reservation.metadata = json!({"groupId":"group", "index":0});
    assert!(matches!(
        configure_local_wave(&mut wave, &decl, &parent, None),
        Err(WaveError::InvalidBranchInput)
    ));
}

#[test]
fn local_child_initial_v2_validates_pins_and_binds_variables() {
    let mut parent = parent();
    parent.executions.push(execution("execution", json!(null)));
    parent
        .executions
        .push(execution("source-execution", json!({"answer":42})));
    let mut decl = declaration();
    decl.item_variable = Some("item".into());
    decl.include_step_outputs
        .push(StepId::new("source").unwrap());
    let mut wave = wave(&parent, &decl, 1);
    configure_local_wave(&mut wave, &decl, &parent, None).unwrap();
    let child = local_child_initial(&parent, &wave, &wave.branches[0]).unwrap();
    assert_eq!(child.variables["existing"], json!(1));
    assert_eq!(child.variables["item"], json!(0));
    assert_eq!(
        child.variables["stepOutputs"]["source"],
        json!({"answer":42})
    );

    let mut changed_parent = parent.clone();
    changed_parent.variables = json!({"existing":2});
    assert!(matches!(
        local_child_initial(&changed_parent, &wave, &wave.branches[0]),
        Err(StoreError::InvocationConflict)
    ));
    for (field, value) in [
        ("sha256", json!("wrong")),
        ("bytes", json!(0)),
        ("executionId", json!("wrong")),
    ] {
        let mut branch = wave.branches[0].clone();
        branch.reservation.metadata["stepOutputs"][0][field] = value;
        assert!(
            matches!(
                local_child_initial(&parent, &wave, &branch),
                Err(StoreError::InvocationConflict)
            ),
            "{field}"
        );
    }
}

#[test]
fn item_variable_collision_rejected() {
    let parent = parent();
    let mut decl = declaration();
    decl.item_variable = Some("existing".into());
    let mut wave = wave(&parent, &decl, 1);
    assert!(matches!(
        configure_local_wave(&mut wave, &decl, &parent, None),
        Err(WaveError::InvalidBranchInput)
    ));
}

#[test]
fn dependencies_cycle_rejected() {
    let input = json!({"items":[{"id":"a","after":["b"]},{"id":"b","after":["a"]}],"done":[]});
    assert!(matches!(
        plan_graph(&dependent(), &input),
        Err(WaveError::Declaration(FanoutError::CyclicDependencies))
    ));
    let unknown = json!({"items":[{"id":"a","after":["missing"]}],"done":[]});
    assert!(matches!(
        plan_graph(&dependent(), &unknown),
        Err(WaveError::Declaration(FanoutError::UnknownDependency(_)))
    ));
}

fn completed() -> LocalFanoutReceipt {
    LocalFanoutReceipt {
        status: LocalFanoutStatus::Completed,
        output: None,
        failure_kind: None,
        blocked_by: vec![],
    }
}

#[test]
fn dependencies_order_waves() {
    let input = json!({"items":[{"id":"a","after":[]},{"id":"b","after":["a"]},{"id":"c","after":["a"]},{"id":"d","after":["b","c"]}],"done":[]});
    let graph = plan_graph(&dependent(), &input).unwrap();
    let mut receipts = BTreeMap::new();
    assert_eq!(ready(&graph, &receipts), ["a"]);
    assert!(blocked(FanoutFailurePolicy::CollectAll, &graph, &receipts).is_empty());
    receipts.insert("a".into(), completed());
    assert_eq!(ready(&graph, &receipts), ["b", "c"]);
    assert!(blocked(FanoutFailurePolicy::CollectAll, &graph, &receipts).is_empty());
    receipts.insert("b".into(), completed());
    receipts.insert("c".into(), completed());
    assert_eq!(ready(&graph, &receipts), ["d"]);
    assert!(blocked(FanoutFailurePolicy::CollectAll, &graph, &receipts).is_empty());
    receipts.insert(
        "b".into(),
        LocalFanoutReceipt {
            status: LocalFanoutStatus::Failed,
            ..completed()
        },
    );
    assert!(ready(&graph, &receipts).is_empty());
    assert_eq!(
        blocked(FanoutFailurePolicy::CollectAll, &graph, &receipts),
        ["d"]
    );
}

#[test]
fn include_step_outputs_bounded() {
    const LIMIT: usize = 1024 * 1024;
    let mut parent = parent();
    let output = json!("x".repeat(LIMIT - 2));
    assert_eq!(serde_json::to_vec(&output).unwrap().len(), LIMIT);
    parent.executions.push(execution("old", json!("old")));
    parent.executions.push(execution("latest", output.clone()));
    let mut decl = declaration();
    decl.include_step_outputs
        .push(StepId::new("source").unwrap());
    let mut wave = wave(&parent, &decl, 256);
    configure_local_wave(&mut wave, &decl, &parent, None).unwrap();
    for branch in &wave.branches {
        let metadata = LocalFanoutDispatch::from_metadata(&branch.reservation.metadata).unwrap();
        assert_eq!(metadata.step_outputs.len(), 1);
        let pin = &metadata.step_outputs[0];
        assert_eq!(pin.step_id.as_str(), "source");
        assert_eq!(pin.execution_id.as_str(), "latest");
        assert_eq!(pin.sha256, dispatch_digest(&output));
        assert_eq!(pin.bytes, LIMIT);
    }
    assert!(serde_json::to_vec(&wave).unwrap().len() < 16_000_000);
    parent
        .executions
        .push(execution("too-large", json!("x".repeat(LIMIT - 1))));
    assert!(matches!(
        configure_local_wave(&mut wave, &decl, &parent, None),
        Err(WaveError::StepOutputsTooLarge)
    ));
}

#[test]
fn unknown_step_output_rejected() {
    let source = serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n1","kind":"agent"}], "transitions":[{"fromStepId":"n1", "target":{"kind":"fanout", "targetStepId":"n1", "joinStepId":"n1", "fanoutDecl":{"groupId":"g", "itemsFrom":"/items", "includeStepOutputs":["missing"]}}}]})).unwrap();
    let definition = WorkflowDefinition::materialize(source).unwrap();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let issues = DefaultValidator.validate(definition, &context).unwrap_err();
    assert!(issues.iter().any(|issue| issue.code == "unknownStepOutput"));
}

#[test]
fn branches_and_dependencies_rejected_by_full_validator() {
    let source = serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n1","kind":"agent"}], "transitions":[{"fromStepId":"n1", "target":{"kind":"fanout", "targetStepId":"n1", "joinStepId":"n1", "fanoutDecl":{"groupId":"g", "itemsFrom":"/items", "branches":[{"id":"a"}], "dependencies":{"branchIdFrom":"/id", "dependsOnFrom":"/deps"}}}}]})).unwrap();
    let definition = WorkflowDefinition::materialize(source).unwrap();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let issues = DefaultValidator.validate(definition, &context).unwrap_err();
    assert!(issues.iter().any(|issue| issue.code == "invalidFanout"));
}
