use super::resume_fixture_support as support;
use super::*;

#[tokio::test]
async fn real_resume_reopens_sqlite_and_rejects_contended_or_wrong_owner() {
    use noko_graphql::execution::ResumeSessionInput;
    use noko_retention::exec_lock::SessionExecutionLockRegistry;
    let root = std::env::temp_dir().join(format!("noko-resume-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let lock_dir = root.join("locks");
    std::fs::create_dir(&lock_dir).unwrap();
    let registry = Arc::new(SessionExecutionLockRegistry::new(
        noko_fsafe::Root::open(&lock_dir, true, None).unwrap(),
        root.join("runtime-message-log.sqlite"),
    ));
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let factory = Arc::new(Factory {
        clock: clock.clone(),
        output: Arc::new(Output(Mutex::new(None))),
        wait_seconds: 0,
    });
    let provider = SqliteExecutionProvider::new(store.clone(), factory.clone(), clock.clone())
        .with_execution_locks(registry.clone());
    let mut configured = input();
    configured.default_timeout_ms = Some(30_000);
    let completed = provider
        .execute_workflow(&principal("owner"), configured)
        .await
        .unwrap();
    let loaded = store
        .load_owned_snapshot_with_admission(&SessionId::new(completed.session_id).unwrap(), "owner")
        .unwrap()
        .unwrap();
    let admission = loaded.admission.unwrap();
    assert_eq!(admission["defaultTimeoutMs"], 30_000);
    let mut snapshot = loaded.snapshot;
    let id = SessionId::new(uuid::Uuid::new_v4().to_string()).unwrap();
    snapshot.session_id = id.clone();
    snapshot.root_session_id = id.clone();
    snapshot.status = SessionStatus::Suspended;
    snapshot.current_step_id = Some(StepId::new("start").unwrap());
    snapshot.executions.clear();
    let modern = snapshot.clone();
    snapshot
        .metadata
        .as_object_mut()
        .unwrap()
        .remove("_nokoLoopOverrideVersion");
    snapshot.metadata["_nokoRecoveryWitness"]
        .as_object_mut()
        .unwrap()
        .remove("loopOverride");
    snapshot
        .metadata
        .as_object_mut()
        .unwrap()
        .remove("_nokoDefaultTimeoutVersion");
    snapshot.metadata["_nokoRecoveryWitness"]
        .as_object_mut()
        .unwrap()
        .remove("defaultTimeoutMs");
    store
        .create_owned_snapshot(&snapshot, "owner", "trusted")
        .unwrap();
    let legacy_id = id.clone();
    let driver: Arc<dyn noko_runner::runner::execution::StepExecutionDriver> =
        Arc::new(support::Driver {
            signal: Mutex::new(None),
            wait: false,
        });
    let resume_factory = Arc::new(support::FixtureFactory {
        driver,
        clock: clock.clone(),
        local: false,
    });
    let seed_provider = support::provider(store.clone(), resume_factory.clone(), registry.clone());
    let mut seed_input = input();
    seed_input.max_steps = Some(3);
    let seed = seed_provider
        .execute_workflow(&principal("owner"), seed_input)
        .await
        .unwrap();
    let loaded = store
        .load_owned_snapshot_with_admission(&SessionId::new(seed.session_id).unwrap(), "owner")
        .unwrap()
        .unwrap();
    let seed_snapshot = loaded.snapshot;
    let seed_admission = loaded.admission.unwrap();
    let suspended = support::suspend(
        &store,
        &registry,
        &resume_factory,
        seed_snapshot.clone(),
        &seed_admission,
    )
    .await;
    let continued_valid = support::suspend(
        &store,
        &registry,
        &resume_factory,
        seed_snapshot,
        &seed_admission,
    )
    .await;
    let id = suspended.session_id.clone();
    drop(seed_provider);
    drop(provider);
    drop(store);
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let without_locks =
        SqliteExecutionProvider::new(store.clone(), resume_factory.clone(), clock.clone());
    let provider = support::provider(store.clone(), resume_factory, registry.clone());
    let legacy_provider = SqliteExecutionProvider::new(store.clone(), factory, clock)
        .with_execution_locks(registry.clone());
    assert!(
        legacy_provider
            .resume_session(
                &principal("owner"),
                ResumeSessionInput {
                    workflow_id: "fixture".into(),
                    session_id: legacy_id.to_string(),
                    manager_session_id: None
                }
            )
            .await
            .is_err()
    );
    let request = || ResumeSessionInput {
        workflow_id: "fixture".into(),
        session_id: id.as_str().into(),
        manager_session_id: None,
    };
    assert!(
        without_locks
            .resume_session(&principal("owner"), request())
            .await
            .is_err()
    );
    assert!(
        provider
            .resume_session(&principal("other"), request())
            .await
            .is_err()
    );
    let mut wrong = request();
    wrong.workflow_id = "wrong".into();
    assert!(
        provider
            .resume_session(&principal("owner"), wrong)
            .await
            .is_err()
    );
    let lock = registry.acquire(id.as_str(), false).unwrap();
    assert!(
        provider
            .resume_session(&principal("owner"), request())
            .await
            .is_err()
    );
    assert_eq!(
        store.load_owned_snapshot(&id, "owner").unwrap().unwrap().1,
        suspended
    );
    drop(lock);
    for alteration in 0..7 {
        let mut incompatible = modern.clone();
        let other_id = SessionId::new(uuid::Uuid::new_v4().to_string()).unwrap();
        incompatible.session_id = other_id.clone();
        incompatible.root_session_id = other_id.clone();
        match alteration {
            0 => {
                incompatible
                    .metadata
                    .as_object_mut()
                    .unwrap()
                    .remove("_nokoRecoveryWitness");
            }
            1 => incompatible.metadata["_nokoRecoveryWitness"]["definition"]["id"] = json!("drift"),
            2 => incompatible.metadata = snapshot.metadata.clone(),
            3 => {
                incompatible.metadata["_nokoLoopOverrideVersion"]["input"] = json!(1);
                incompatible.metadata["_nokoRecoveryWitness"]["loopOverride"]["input"] = json!(1);
                incompatible.metadata["_nokoRecoveryWitness"]["maxLoopIterations"] = json!(1);
            }
            4 => incompatible.metadata["_nokoRecoveryWitness"]["maxSteps"] = json!(1),
            5 => {
                incompatible
                    .metadata
                    .as_object_mut()
                    .unwrap()
                    .remove("_nokoDefaultTimeoutVersion");
                incompatible.metadata["_nokoRecoveryWitness"]
                    .as_object_mut()
                    .unwrap()
                    .remove("defaultTimeoutMs");
            }
            _ => incompatible.metadata["_nokoRecoveryWitness"]["defaultTimeoutMs"] = json!(30_001),
        }
        store
            .create_owned_snapshot_with_admission(&incompatible, "owner", "trusted", &admission)
            .unwrap();
        let bad = ResumeSessionInput {
            workflow_id: "fixture".into(),
            session_id: other_id.as_str().into(),
            manager_session_id: None,
        };
        assert!(
            legacy_provider
                .resume_session(&principal("owner"), bad)
                .await
                .is_err()
        );
        assert_eq!(
            store
                .load_owned_snapshot(&other_id, "owner")
                .unwrap()
                .unwrap()
                .1,
            incompatible
        );
    }
    let continued_id = continued_valid.session_id.clone();
    let continue_input = noko_graphql::execution::ContinueSessionInput {
        workflow_id: "fixture".into(),
        session_id: continued_id.as_str().into(),
        input: noko_graphql::registry::WorkflowJsonObject::new(
            json!({"answer": "unsafe replacement"}),
        )
        .unwrap(),
    };
    assert!(
        provider
            .continue_session(&principal("owner"), continue_input)
            .await
            .unwrap()
            .accepted
    );
    let after_continue = store
        .load_owned_snapshot(&continued_id, "owner")
        .unwrap()
        .unwrap()
        .1;
    assert_eq!(after_continue.status, SessionStatus::Completed);
    assert_eq!(after_continue.variables, json!({"answer":42}));
    let result = provider
        .resume_session(&principal("owner"), request())
        .await
        .unwrap();
    assert_eq!(result.status.as_deref(), Some("completed"));
    assert_eq!(
        result.lineage.unwrap().source_step_id.as_deref(),
        Some("start")
    );
    let resumed = store.load_owned_snapshot(&id, "owner").unwrap().unwrap().1;
    assert_eq!(resumed.status, SessionStatus::Completed);
    assert_eq!(resumed.executions.len(), 3);
    assert_eq!(
        resumed
            .recovery_lineage
            .clone()
            .unwrap()
            .source_step_id
            .as_deref(),
        Some("start")
    );
    // A second resume reports the finished session without touching it.
    let again = provider
        .resume_session(&principal("owner"), request())
        .await
        .unwrap();
    assert_eq!(again.status.as_deref(), Some("completed"));
    assert_eq!(
        store.load_owned_snapshot(&id, "owner").unwrap().unwrap().1,
        resumed
    );
    // The terminal answer is only for the owner.
    assert!(
        provider
            .resume_session(&principal("intruder"), request())
            .await
            .is_err()
    );
    drop(without_locks);
    drop(provider);
    drop(store);
    drop(registry);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn resumed_runner_survives_waiter_abort_and_can_be_stopped() {
    use noko_graphql::execution::ResumeSessionInput;
    use noko_retention::exec_lock::SessionExecutionLockRegistry;
    let root = std::env::temp_dir().join(format!("noko-resume-cancel-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let locks = root.join("locks");
    std::fs::create_dir(&locks).unwrap();
    let registry = Arc::new(SessionExecutionLockRegistry::new(
        noko_fsafe::Root::open(&locks, true, None).unwrap(),
        root.join("runtime-message-log.sqlite"),
    ));
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let driver: Arc<dyn noko_runner::runner::execution::StepExecutionDriver> =
        Arc::new(support::Driver {
            signal: Mutex::new(None),
            wait: false,
        });
    let quick = Arc::new(support::FixtureFactory {
        driver,
        clock: clock.clone(),
        local: false,
    });
    let seed = support::provider(store.clone(), quick.clone(), registry.clone());
    let mut seed_input = input();
    seed_input.max_steps = Some(3);
    let finished = seed
        .execute_workflow(&principal("owner"), seed_input)
        .await
        .unwrap();
    let loaded = store
        .load_owned_snapshot_with_admission(&SessionId::new(finished.session_id).unwrap(), "owner")
        .unwrap()
        .unwrap();
    let snapshot = support::suspend(
        &store,
        &registry,
        &quick,
        loaded.snapshot,
        &loaded.admission.unwrap(),
    )
    .await;
    let id = snapshot.session_id;
    let (tx, rx) = oneshot::channel();
    let driver: Arc<dyn noko_runner::runner::execution::StepExecutionDriver> =
        Arc::new(support::Driver {
            signal: Mutex::new(Some(tx)),
            wait: true,
        });
    let slow = Arc::new(support::FixtureFactory {
        driver,
        clock: clock.clone(),
        local: false,
    });
    let provider = Arc::new(support::provider(store.clone(), slow, registry.clone()));
    let request = || ResumeSessionInput {
        workflow_id: "fixture".into(),
        session_id: id.as_str().into(),
        manager_session_id: None,
    };
    let mut run = {
        let provider = provider.clone();
        let request = request();
        tokio::spawn(async move { provider.resume_session(&principal("owner"), request).await })
    };
    let published_session = tokio::time::timeout(std::time::Duration::from_secs(10), async {
        tokio::select! {
            published = rx => published.expect("runner dropped publication notification"),
            result = &mut run => match result {
                Ok(Err(error)) => panic!("runner failed before publication: {error:?}"),
                Ok(Ok(_)) => panic!("runner completed before publication"),
                Err(error) => panic!("runner task failed before publication: {error}"),
            },
        }
    })
    .await
    .expect("runner did not publish within 10 seconds");
    assert_eq!(published_session, id.as_str());
    assert!(
        provider
            .resume_session(&principal("owner"), request())
            .await
            .is_err()
    );
    run.abort();
    assert!(registry.acquire(id.as_str(), false).is_err());
    let stopped = provider
        .stop_session(&principal("owner"), stop(id.as_str(), "fixture"))
        .await
        .unwrap();
    assert_eq!(stopped.status.as_deref(), Some("cancelled"));
    assert_eq!(
        store
            .load_owned_snapshot(&id, "owner")
            .unwrap()
            .unwrap()
            .1
            .status,
        SessionStatus::Cancelled
    );
    drop(seed);
    drop(provider);
    drop(store);
    drop(registry);
    std::fs::remove_dir_all(root).unwrap();
}

struct LocalRouteFactory(Factory);
impl ExecutionFactory for LocalRouteFactory {
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        let mut trusted = self.0.resolve(name, instance)?;
        trusted.definition = WorkflowDefinition::materialize(serde_json::from_value(json!({
            "id":"fixture",
            "nodes":[{"id":"start","kind":"projection"},{"id":"wait","kind":"sleep"}],
            "loop":{"gates":[{"id":"review","stepId":"start"}]},
            "transitions":[
                {"fromStepId":"start","target":{"kind":"local","toStepId":"wait","label":"primary"}},
                {"fromStepId":"start","target":{"kind":"local","toStepId":"wait","label":"secondary"}}
            ]
        })).unwrap()).unwrap();
        Ok(trusted)
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        _payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        self.0.driver(workflow, _payloads)
    }
}

#[tokio::test]
async fn local_routes_graphql_owner_snapshot_and_resume() {
    use async_graphql::{EmptySubscription, Request, Schema};
    use noko_graphql::execution::{ExecutionMutation, ExecutionQuery, ResumeSessionInput};
    use noko_retention::exec_lock::SessionExecutionLockRegistry;

    let root = std::env::temp_dir().join(format!("noko-local-route-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let locks = root.join("locks");
    std::fs::create_dir(&locks).unwrap();
    let registry = Arc::new(SessionExecutionLockRegistry::new(
        noko_fsafe::Root::open(&locks, true, None).unwrap(),
        root.join("runtime-message-log.sqlite"),
    ));
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let factory = Arc::new(LocalRouteFactory(Factory {
        clock: clock.clone(),
        output: Arc::new(Output(Mutex::new(None))),
        wait_seconds: 0,
    }));
    let provider = Arc::new(
        SqliteExecutionProvider::new(store.clone(), factory.clone(), clock.clone())
            .with_execution_locks(registry.clone())
            .with_local_routes(),
    );
    let schema = Schema::build(
        ExecutionQuery(provider.clone()),
        ExecutionMutation(provider.clone()),
        EmptySubscription,
    )
    .finish();
    let execute = schema.execute(Request::new(
        "mutation { executeWorkflow(input: {workflowName: \"trusted\", runtimeVariables: {primary: true, secondary: false, answer: 42}, maxSteps: 2}) { sessionId status } }"
    ).data(principal("owner"))).await;
    assert!(execute.errors.is_empty(), "{:?}", execute.errors);
    let result = execute.data.into_json().unwrap();
    assert_eq!(result["executeWorkflow"]["status"], "completed");
    let id = SessionId::new(result["executeWorkflow"]["sessionId"].as_str().unwrap()).unwrap();
    let query = format!(
        "{{ workflowExecution(workflowExecutionId: \"{}\") {{ session {{ sessionId transitions {{ when }} }} }} }}",
        id.as_str()
    );
    let owner = schema
        .execute(Request::new(&query).data(principal("owner")))
        .await;
    assert!(owner.errors.is_empty(), "{:?}", owner.errors);
    assert_eq!(
        owner.data.into_json().unwrap()["workflowExecution"]["session"]["transitions"],
        json!([{"when":"primary"},{"when":null}])
    );
    let other = schema
        .execute(Request::new(&query).data(principal("other")))
        .await;
    assert!(other.errors.is_empty(), "{:?}", other.errors);
    assert_eq!(
        other.data.into_json().unwrap()["workflowExecution"],
        Value::Null
    );
    let reopened = SqliteStore::from_database(schema::open(&root).unwrap());
    assert!(
        reopened
            .load_owned_snapshot(&id, "other")
            .unwrap()
            .is_none()
    );
    let loaded = reopened
        .load_owned_snapshot_with_admission(&id, "owner")
        .unwrap()
        .unwrap();
    let snapshot = loaded.snapshot;
    assert!(
        reopened
            .review_receipt(&id, &snapshot.executions[0].execution_id)
            .unwrap()
            .is_some()
    );
    assert_eq!(snapshot.messages.len(), 1);
    let message = &snapshot.messages[0];
    assert_eq!(message.from_step_id.as_str(), "start");
    assert_eq!(message.to_step_id.as_str(), "wait");
    assert_eq!(
        message.source_step_execution_id,
        snapshot.executions[0].execution_id
    );
    assert_eq!(
        message.payload,
        json!({"primary":true,"secondary":false,"answer":42,"_rielaInput":{"communicationIds":[],"messages":[],"sourceStepIds":[],"stepId":"start","workflowExecutionId":id.as_str()}})
    );
    let driver: Arc<dyn noko_runner::runner::execution::StepExecutionDriver> =
        Arc::new(support::Driver {
            signal: Mutex::new(None),
            wait: false,
        });
    let resume_factory = Arc::new(support::FixtureFactory {
        driver,
        clock: clock.clone(),
        local: true,
    });
    let resume_provider =
        support::provider(store.clone(), resume_factory.clone(), registry.clone());
    let mut seed_input = input();
    seed_input.max_steps = Some(3);
    seed_input.runtime_variables = Some(
        noko_graphql::registry::WorkflowJsonObject::new(
            json!({"primary":false,"secondary":true,"answer":42}),
        )
        .unwrap(),
    );
    let seed = resume_provider
        .execute_workflow(&principal("owner"), seed_input)
        .await
        .unwrap();
    let loaded = store
        .load_owned_snapshot_with_admission(&SessionId::new(seed.session_id).unwrap(), "owner")
        .unwrap()
        .unwrap();
    let suspended = support::suspend(
        &store,
        &registry,
        &resume_factory,
        loaded.snapshot,
        &loaded.admission.unwrap(),
    )
    .await;
    let resumed_id = suspended.session_id.clone();
    let request = || ResumeSessionInput {
        workflow_id: "fixture".into(),
        session_id: resumed_id.as_str().into(),
        manager_session_id: None,
    };
    let wrong_mode = SqliteExecutionProvider::new(store.clone(), resume_factory.clone(), clock)
        .with_execution_locks(registry.clone())
        .with_direct_driver(
            noko_graphql::execution::DirectDriverRegistration::new(
                "resume-fixture-v1".into(),
                resume_factory.driver.clone(),
            )
            .unwrap(),
        );
    assert!(
        wrong_mode
            .resume_session(&principal("owner"), request())
            .await
            .is_err()
    );
    assert!(
        resume_provider
            .resume_session(&principal("other"), request())
            .await
            .is_err()
    );
    assert_eq!(
        store
            .load_owned_snapshot(&resumed_id, "owner")
            .unwrap()
            .unwrap()
            .1,
        suspended
    );
    assert_eq!(
        resume_provider
            .resume_session(&principal("owner"), request())
            .await
            .unwrap()
            .status
            .as_deref(),
        Some("completed")
    );
    let resumed = reopened
        .load_owned_snapshot(&resumed_id, "owner")
        .unwrap()
        .unwrap()
        .1;
    assert!(
        reopened
            .review_receipt(&resumed_id, &resumed.executions[1].execution_id)
            .unwrap()
            .is_some()
    );
    assert_eq!(
        resumed.executions[1]
            .selected_transition_label()
            .unwrap()
            .as_str(),
        "secondary"
    );
    assert_eq!(resumed.messages.len(), 1);
    assert_eq!(resumed.messages[0].payload["secondary"], true);
    drop(schema);
    drop(provider);
    drop(wrong_mode);
    drop(reopened);
    drop(store);
    drop(registry);
    std::fs::remove_dir_all(root).unwrap();
}
