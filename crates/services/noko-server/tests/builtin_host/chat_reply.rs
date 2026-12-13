use super::handover::Fixture;
use super::*;
use noko_clock::{FakeClock, InstantUtc};
use noko_graphql::execution::{
    ExecuteWorkflowInput, ExecutionPrincipal, SqliteExecutionProvider, TrustedInboundEvent,
    TrustedInboundPersona, TrustedInboundReply,
};
use noko_registry::{
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
};
use noko_server::builtin_execution::{
    ChatReplyAuthority, InlineCatalogFactory, InlineDispatchPorts, OutboundConnector,
    OutboundMessage, OutboundResult, PersonaRouterAuthority, ServerNativeHost,
    catalog_execution_factory,
};
use noko_sqlitex::turso::params;
use noko_workflow::{
    model::{NodeId, PluginId},
    validate::PluginCatalog,
};
use std::os::unix::fs::PermissionsExt;

#[tokio::test]
async fn inbound_reply_uses_exact_event_grant() {
    scenario(Outcome::Delivered, false, false).await;
}

#[tokio::test]
async fn uncertain_delivery_cannot_be_replayed() {
    scenario(Outcome::Uncertain, false, false).await;
}

#[tokio::test]
async fn concurrent_duplicate_admissions_have_one_winner() {
    scenario(Outcome::Delivered, true, false).await;
}

#[tokio::test]
async fn rejected_reply_is_settled() {
    scenario(Outcome::Rejected, false, false).await;
}

#[tokio::test]
async fn failed_before_reply_is_settled() {
    scenario(Outcome::BeforeReply, false, false).await;
}

#[tokio::test]
async fn crash_after_commit_before_dispatch_resume_settles_without_reply() {
    scenario(Outcome::Delivered, false, true).await;
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Outcome {
    Delivered,
    Uncertain,
    Rejected,
    BeforeReply,
}

async fn scenario(outcome: Outcome, concurrent: bool, crash_resume: bool) {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let dir = root.join("workflows/fixture");
    std::fs::create_dir_all(&dir).unwrap();
    let text = if outcome == Outcome::BeforeReply {
        "x".repeat(4097)
    } else {
        "Synthetic reply".into()
    };
    std::fs::write(dir.join("workflow.json"), serde_json::to_vec(&json!({
        "id":"fixture", "nodes":[{"id":"n", "kind":"plugin", "pluginId":"noko/chat-reply-worker", "version":"1", "config":{"textTemplate":text}}],
        "steps":[{"id":"s", "nodeId":"n"}]
    })).unwrap()).unwrap();
    let second_dir = root.join("workflows/fixture-second");
    std::fs::create_dir_all(&second_dir).unwrap();
    std::fs::write(second_dir.join("workflow.json"), serde_json::to_vec(&json!({
        "id":"fixture-second", "nodes":[{"id":"n", "kind":"plugin", "pluginId":"noko/chat-reply-worker", "version":"1", "config":{"textTemplate":"Synthetic reply"}}],
        "steps":[{"id":"s", "nodeId":"n"}]
    })).unwrap()).unwrap();
    std::fs::create_dir_all(root.join("project")).unwrap();
    std::fs::create_dir_all(root.join("temporary-workflows/.registry-state/locks")).unwrap();
    std::fs::create_dir_all(root.join("temporary-workflows/.registry-state/transactions")).unwrap();
    std::fs::set_permissions(
        root.join("temporary-workflows/.registry-state"),
        std::fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    std::fs::create_dir_all(root.join("temporary")).unwrap();
    let catalog = Arc::new(Catalog::new(
        root.join("project"),
        root.clone(),
        MutableRegistry::new(root.join("temporary-workflows"), root.join("temporary")),
    ));
    let origin = catalog
        .resolve(&WorkflowQuery {
            scope: WorkflowScope::User,
            name: "fixture".into(),
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap()
        .candidate
        .origin_id;
    let second_origin = catalog
        .resolve(&WorkflowQuery {
            scope: WorkflowScope::User,
            name: "fixture-second".into(),
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap()
        .candidate
        .origin_id;
    let second_id = WorkflowId::new("fixture-second").unwrap();
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock = Arc::new(FakeClock::new(
        "2026-12-01T04:00:00Z".parse::<InstantUtc>().unwrap(),
    ));
    let id = WorkflowId::new("fixture").unwrap();
    let inline = Arc::new(InlineCatalogFactory {
        catalog,
        selectors: [
            ("fixture".into(), (origin.clone(), id.clone())),
            (
                "fixture-second".into(),
                (second_origin.clone(), second_id.clone()),
            ),
        ]
        .into(),
        plugins: PluginCatalog {
            allowed: [PluginId::new("noko/chat-reply-worker").unwrap()].into(),
        },
        actions: vec![],
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock,
            monitored: Arc::new(Fixture),
            monitored_factory: None,
            output: Arc::new(Fixture),
            projector: Arc::new(Fixture),
            plugin_resolver: None,
            plugin_executor: None,
            distributed: None,
            inputs: [(
                (origin.clone(), id.clone(), NodeId::new("n").unwrap()),
                json!({"text":"spoof alpha"}),
            )]
            .into(),
        },
    });
    let connector = Arc::new(SyntheticConnector {
        outcome: Some(outcome),
        ..Default::default()
    });
    let reply = TrustedInboundReply {
        destination: "room-a".into(),
        capability: "cap-a".into(),
    };
    let make_config = |store| {
        let mut config = ports(root.clone(), store);
        config.grants.insert(
            (origin.clone(), id.clone()),
            WorkflowGrants {
                caller_ceiling: ScopeSet::new(["noko/chat-reply-worker"]).unwrap(),
                persona_router: Some(PersonaRouterAuthority {
                    caller: "owner-a".into(),
                    tenant: "tenant-a".into(),
                    scope: "room-a".into(),
                    personas: ["alpha".into(), "beta".into()].into(),
                }),
                chat_reply: Some(ChatReplyAuthority {
                    caller: "owner-a".into(),
                    tenant: "tenant-a".into(),
                    scope: "room-a".into(),
                    receipt: "receipt-a".into(),
                    reply: reply.clone(),
                    connector: connector.clone(),
                }),
                ..Default::default()
            },
        );
        let second_grant = config
            .grants
            .get(&(origin.clone(), id.clone()))
            .unwrap()
            .clone();
        config
            .grants
            .insert((second_origin.clone(), second_id.clone()), second_grant);
        config
    };
    let factory = catalog_execution_factory(
        inline.clone(),
        Arc::new(ServerNativeHost::new(BTreeMap::new())),
        make_config(store.clone()),
    )
    .unwrap();
    let provider = Arc::new(
        SqliteExecutionProvider::new(store.clone(), factory, Arc::new(SystemClock))
            .with_local_routes(),
    );
    let principal = ExecutionPrincipal::for_test("owner-a", noko_graphql::Scope::Operate, true);
    let input = ExecuteWorkflowInput {
        topic: None,
        workflow_name: "fixture".into(),
        runtime_variables: None,
        instance_identity: None,
        node_patch: None,
        max_steps: None,
        max_concurrency: None,
        max_loop_iterations: None,
        disable_default_loop_guard: None,
        default_timeout_ms: None,
        bot_id: None,
        stall_recovery: None,
    };
    let event = TrustedInboundEvent {
        origin: origin.clone(),
        workflow_id: id.clone(),
        receipt: "receipt-a".into(),
        caller: "owner-a".into(),
        tenant: "tenant-a".into(),
        scope: "room-a".into(),
        text: "hello beta".into(),
        reply: Some(reply.clone()),
        personas: vec![
            TrustedInboundPersona {
                id: "alpha".into(),
                scope: "room-a".into(),
            },
            TrustedInboundPersona {
                id: "beta".into(),
                scope: "room-a".into(),
            },
        ],
    };
    for wrong in [
        {
            let mut e = event.clone();
            e.receipt = "receipt-wrong".into();
            e
        },
        {
            let mut e = event.clone();
            e.tenant = "tenant-wrong".into();
            e
        },
        {
            let mut e = event.clone();
            e.origin = "origin-wrong".into();
            e
        },
        {
            let mut e = event.clone();
            e.reply.as_mut().unwrap().destination = "room-wrong".into();
            e
        },
        {
            let mut e = event.clone();
            e.reply.as_mut().unwrap().capability = "cap-wrong".into();
            e
        },
    ] {
        assert!(
            provider
                .execute_inbound_workflow(&principal, input.clone(), Some(wrong))
                .await
                .is_err()
        );
    }
    // The driver has been bound at this point, but this timeout cannot be
    // supported by the chat reply connector. Retrying must remain possible.
    let mut rejected_input = input.clone();
    rejected_input.default_timeout_ms = Some(1000);
    let rejection = match provider
        .execute_inbound_workflow(&principal, rejected_input, Some(event.clone()))
        .await
    {
        Err(error) => error,
        Ok(_) => panic!("unsupported timeout must be rejected"),
    };
    assert_eq!(rejection.code, "INVALID_EXECUTION");
    assert_eq!(connector.messages.lock().unwrap().len(), 0);

    // Fail session persistence after the receipt insert in the same transaction.
    store
        .immediate_transaction(|tx| {
            tx.connection().execute_batch(
            "CREATE TRIGGER reject_test_session BEFORE INSERT ON workflow_runtime_snapshots \
             BEGIN SELECT RAISE(ABORT, 'injected session failure'); END;",
        ).unwrap();
            Ok(())
        })
        .unwrap();
    let rejected = match provider
        .execute_inbound_workflow(&principal, input.clone(), Some(event.clone()))
        .await
    {
        Err(error) => error,
        Ok(_) => panic!("injected session failure must be rejected"),
    };
    assert_eq!(rejected.code, "INBOUND_RECEIPT_UNAVAILABLE");
    store
        .immediate_transaction(|tx| {
            let counts: (i64, i64, i64) = tx
                .connection()
                .query_row(
                    "SELECT (SELECT count(*) FROM workflow_inbound_receipts), \
             (SELECT count(*) FROM workflow_inbound_receipt_state), \
             (SELECT count(*) FROM workflow_runtime_snapshots)",
                    [],
                    |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
                )
                .unwrap();
            assert_eq!(counts, (0, 0, 0));
            tx.connection()
                .execute_batch("DROP TRIGGER reject_test_session")
                .unwrap();
            Ok(())
        })
        .unwrap();
    assert_eq!(connector.messages.lock().unwrap().len(), 0);

    let result = if concurrent {
        // Separate runtimes and a barrier exercise admission from independent threads.
        let barrier = Arc::new(std::sync::Barrier::new(2));
        let (first, second) = std::thread::scope(|scope| {
            let run = || {
                let provider = provider.clone();
                let barrier = barrier.clone();
                let principal = principal.clone();
                let input = input.clone();
                let event = event.clone();
                scope.spawn(move || {
                    let runtime = tokio::runtime::Builder::new_current_thread()
                        .enable_all()
                        .build()
                        .unwrap();
                    barrier.wait();
                    runtime.block_on(async {
                        for _ in 0..1000 {
                            let result = provider.execute_inbound_workflow(
                                &principal,
                                input.clone(),
                                Some(event.clone()),
                            ).await;
                            if !matches!(&result, Err(error) if error.code == "EXECUTION_TEMPORARILY_UNAVAILABLE") {
                                return result;
                            }
                            tokio::task::yield_now().await;
                        }
                        panic!("catalog remained unavailable during concurrent admission")
                    })
                })
            };
            let first = run();
            let second = run();
            (first.join().unwrap(), second.join().unwrap())
        });
        match (first, second) {
            (Ok(success), Err(duplicate)) | (Err(duplicate), Ok(success)) => {
                assert_eq!(duplicate.code, "INBOUND_RECEIPT_DUPLICATE");
                Ok(success)
            }
            _ => panic!("exactly one concurrent admission must succeed"),
        }
    } else {
        provider
            .execute_inbound_workflow(&principal, input.clone(), Some(event.clone()))
            .await
    };
    let completed_session = if outcome != Outcome::Delivered {
        assert!(matches!(result, Err(error) if error.code == "EXECUTION_FAILED"));
        None
    } else {
        let result = result.unwrap();
        assert_eq!(result.status, "completed");
        Some(result.session_id)
    };
    let (recorded_session, delivered, settlement, terminal): (String, Option<i64>, String, Option<i64>) = store
        .transaction(|tx| {
            Ok(tx.connection().query_row(
                "SELECT session_id, delivered_at, outcome, terminal_at FROM workflow_inbound_receipt_state WHERE origin=?1 AND workflow=?2 AND receipt=?3",
                params![origin.as_str(), id.as_str(), "receipt-a"],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
            ).unwrap())
        })
        .unwrap();
    assert!(!recorded_session.is_empty());
    assert_eq!(delivered.is_some(), outcome == Outcome::Delivered);
    assert_eq!(
        settlement,
        match outcome {
            Outcome::Delivered => "delivered",
            Outcome::Uncertain => "uncertain",
            Outcome::Rejected => "rejected",
            Outcome::BeforeReply => "no_effect",
        }
    );
    assert!(terminal.is_some());
    if let Some(session) = completed_session {
        assert_eq!(recorded_session, session);
    }
    let expected_messages = if outcome == Outcome::BeforeReply {
        vec![]
    } else {
        vec![(
            "room-a".to_owned(),
            "cap-a".to_owned(),
            "receipt-a".to_owned(),
            "Synthetic reply".to_owned(),
        )]
    };
    assert_eq!(*connector.messages.lock().unwrap(), expected_messages);
    if crash_resume {
        use noko_graphql::execution::{
            ExecutionProvider, ResumeSessionInput, SessionExecutionLockRegistry,
        };
        use noko_session::{SessionId, SessionStatus, SessionStore};
        let mut snapshot = store
            .load(&SessionId::new(&recorded_session).unwrap())
            .unwrap();
        let crash_id = SessionId::new("crash-before-dispatch").unwrap();
        snapshot.session_id = crash_id.clone();
        snapshot.root_session_id = crash_id.clone();
        snapshot.status = SessionStatus::Created;
        snapshot.executions.clear();
        snapshot.messages.clear();
        store
            .immediate_transaction(|tx| {
                noko_store_sqlite::inbound_receipts::claim_inbound_receipt_in(
                    tx,
                    &origin,
                    id.as_str(),
                    "crash-event",
                    crash_id.as_str(),
                )?;
                noko_store_sqlite::attempt_proof::create_claimed_in(
                    tx,
                    &snapshot,
                    "owner-a",
                    "fixture",
                    &json!({}),
                    "crash-generation",
                )
            })
            .unwrap();
        store.transaction(|tx| {
            let protocol: i64 = tx.connection().query_row("SELECT count(*) FROM workflow_claim_protocol WHERE session_id=?1", params![crash_id.as_str()], |row| row.get(0)).unwrap();
            let reserved: i64 = tx.connection().query_row("SELECT count(*) FROM workflow_session_claims WHERE session_id=?1 AND generation='crash-generation' AND phase='reserved'", params![crash_id.as_str()], |row| row.get(0)).unwrap();
            assert_eq!((protocol, reserved), (1, 1));
            Ok(())
        }).unwrap();
        let lock_dir = root.join("recovery-locks");
        std::fs::create_dir(&lock_dir).unwrap();
        let locks = Arc::new(SessionExecutionLockRegistry::new(
            noko_fsafe::Root::open(&lock_dir, true, None).unwrap(),
            root.join("recovery-log.sqlite"),
        ));
        let reopened = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
        let factory = catalog_execution_factory(
            inline.clone(),
            Arc::new(ServerNativeHost::new(BTreeMap::new())),
            make_config(reopened.clone()),
        )
        .unwrap();
        let recovery = SqliteExecutionProvider::new(reopened, factory, Arc::new(SystemClock))
            .with_execution_locks(locks)
            .with_local_routes();
        let resumed = recovery
            .resume_session(
                &principal,
                ResumeSessionInput {
                    workflow_id: "fixture".into(),
                    session_id: crash_id.as_str().into(),
                    manager_session_id: None,
                },
            )
            .await
            .unwrap();
        assert_eq!(resumed.status.as_deref(), Some("failed"));
        store.transaction(|tx| {
            let (settlement, terminal): (String, Option<i64>) = tx.connection().query_row(
                "SELECT outcome, terminal_at FROM workflow_inbound_receipt_state WHERE session_id=?1", params![crash_id.as_str()],
                |row| Ok((row.get(0)?, row.get(1)?)),
            ).unwrap();
            assert_eq!(settlement, "no_effect");
            assert!(terminal.is_some());
            Ok(())
        }).unwrap();
        assert_eq!(connector.messages.lock().unwrap().len(), 1);
    }
    if concurrent {
        let mut second_input = input.clone();
        second_input.workflow_name = "fixture-second".into();
        let mut second_event = event.clone();
        second_event.origin = second_origin.clone();
        second_event.workflow_id = second_id.clone();
        let second = provider
            .execute_inbound_workflow(&principal, second_input, Some(second_event))
            .await
            .unwrap();
        assert_eq!(second.status, "completed");
        assert_eq!(connector.messages.lock().unwrap().len(), 2);
    }
    drop(provider);
    drop(store);
    let reopened = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let factory = catalog_execution_factory(
        inline,
        Arc::new(ServerNativeHost::new(BTreeMap::new())),
        make_config(reopened.clone()),
    )
    .unwrap();
    let provider =
        SqliteExecutionProvider::new(reopened, factory, Arc::new(SystemClock)).with_local_routes();
    let replay = match provider
        .execute_inbound_workflow(&principal, input, Some(event))
        .await
    {
        Err(error) => error,
        Ok(_) => panic!("replay must be rejected"),
    };
    assert_eq!(replay.code, "INBOUND_RECEIPT_DUPLICATE");
    assert_eq!(
        connector.messages.lock().unwrap().len(),
        if concurrent {
            2
        } else if outcome == Outcome::BeforeReply {
            0
        } else {
            1
        }
    );
}

#[derive(Default)]
struct SyntheticConnector {
    outcome: Option<Outcome>,
    messages: std::sync::Mutex<Vec<(String, String, String, String)>>,
}
impl OutboundConnector for SyntheticConnector {
    fn send<'a>(
        &'a self,
        message: &'a OutboundMessage,
    ) -> noko_session::AdapterFuture<'a, OutboundResult> {
        Box::pin(async move {
            self.messages.lock().unwrap().push((
                message.destination.clone(),
                message.capability.clone(),
                message.receipt.clone(),
                message.text.clone(),
            ));
            Ok(match self.outcome {
                Some(Outcome::Uncertain) => OutboundResult::Uncertain,
                Some(Outcome::Rejected) => OutboundResult::Rejected,
                _ => OutboundResult::Delivered,
            })
        })
    }
}
