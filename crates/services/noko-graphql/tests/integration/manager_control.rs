mod tests {
    use async_graphql::{EmptySubscription, Request, Schema, async_trait::async_trait};
    use noko_clock::Clock;
    use noko_graphql::execution::{
        ContinueSessionInput, ControlPlaneResult, ExecuteWorkflowInput, ExecuteWorkflowPayload,
        ExecutionRejection, RerunSessionInput, SessionMutationPayload, StopSessionInput,
        WorkflowExecutionSummary,
    };
    use noko_graphql::{Scope, execution::*, manager_test_schema};
    use noko_session::SessionId;
    use noko_session::{
        ExecutionId, ExecutionStatus, SessionSnapshot, SessionStatus, StepExecution,
    };
    use noko_store_sqlite::schema;
    use noko_workflow::model::{NodeId, StepId, WorkflowId};
    use serde_json::json;
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };

    struct Provider(Arc<noko_store_sqlite::SqliteStore>, bool, Arc<AtomicUsize>);
    #[async_trait]
    impl ExecutionProvider for Provider {
        fn manager_store(&self) -> Option<Arc<noko_store_sqlite::SqliteStore>> {
            Some(self.0.clone())
        }
        async fn workflow_execution(
            &self,
            _: &ExecutionPrincipal,
            _: &str,
        ) -> Result<Option<WorkflowExecutionSummary>, ExecutionRejection> {
            unreachable!()
        }
        async fn execute_workflow(
            &self,
            _: &ExecutionPrincipal,
            _: ExecuteWorkflowInput,
        ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
            unreachable!()
        }
        async fn rerun_session(
            &self,
            _: &ExecutionPrincipal,
            _: RerunSessionInput,
        ) -> Result<SessionMutationPayload, ExecutionRejection> {
            unreachable!()
        }
        async fn stop_session(
            &self,
            _: &ExecutionPrincipal,
            _: StopSessionInput,
        ) -> Result<SessionMutationPayload, ExecutionRejection> {
            unreachable!()
        }
        async fn continue_session(
            &self,
            _: &ExecutionPrincipal,
            _: ContinueSessionInput,
        ) -> Result<ControlPlaneResult, ExecutionRejection> {
            unreachable!()
        }
        async fn resume_session(
            &self,
            _: &ExecutionPrincipal,
            _: ResumeSessionInput,
        ) -> Result<SessionMutationPayload, ExecutionRejection> {
            self.2.fetch_add(1, Ordering::SeqCst);
            if self.1 {
                return Err(ExecutionRejection {
                    code: "CONTINUATION_FAILED".into(),
                    message: "test failure".into(),
                });
            }
            Ok(SessionMutationPayload {
                result: ControlPlaneResult {
                    accepted: true,
                    status: "queued".into(),
                    diagnostics: vec![],
                },
                session_id: None,
                status: None,
                lineage: None,
            })
        }
    }
    fn assert_code(response: &async_graphql::Response, expected: &str) {
        assert_eq!(response.errors.len(), 1, "{:?}", response.errors);
        assert_eq!(
            response.errors[0]
                .extensions
                .as_ref()
                .unwrap()
                .get("code")
                .unwrap()
                .to_string(),
            format!("\"{expected}\"")
        );
    }
    #[tokio::test]
    async fn manager_owner_receipts_and_reopen() {
        use std::os::unix::fs::PermissionsExt;
        let root = std::env::temp_dir().join(format!("noko-manager-test-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&root).unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
        let root = root.canonicalize().unwrap();
        let store = Arc::new(noko_store_sqlite::SqliteStore::from_database(
            schema::open(&root).unwrap(),
        ));
        let now = noko_clock::SystemClock.now();
        let id = SessionId::new("session").unwrap();
        let snapshot = SessionSnapshot {
            session_id: id.clone(),
            root_session_id: id,
            parent_session_id: None,
            workflow_id: WorkflowId::new("workflow").unwrap(),
            status: SessionStatus::Suspended,
            failure_kind: None,
            current_step_id: Some(StepId::new("wait").unwrap()),
            created_at: now,
            updated_at: now,
            executions: vec![StepExecution {
                execution_id: ExecutionId::new("exec").unwrap(),
                step_id: StepId::new("start").unwrap(),
                node_id: NodeId::new("start").unwrap(),
                attempt: 1,
                status: ExecutionStatus::Completed,
                failure_kind: None,
                failure_reason: None,
                input_snapshot: json!({}),
                accepted_output: Some(json!({})),
                output_digest: None,
                started_at: now,
                completed_at: Some(now),
                tokens: 0,
                cost: 0,
                duration_ms: 0,
                backend: None,
                metadata: json!({}),
            }],
            messages: vec![],
            variables: json!({}),
            recovery_lineage: None,
            metadata: json!({}),
        };
        store
            .create_owned_snapshot(&snapshot, "owner", "workflow")
            .unwrap();
        let calls = Arc::new(AtomicUsize::new(0));
        let provider: Arc<dyn ExecutionProvider> =
            Arc::new(Provider(store.clone(), false, calls.clone()));
        let schema = manager_test_schema(provider);
        async fn call(
            schema: &Schema<
                impl async_graphql::ObjectType + 'static,
                impl async_graphql::ObjectType + 'static,
                EmptySubscription,
            >,
            user: &str,
            query: &str,
        ) -> async_graphql::Response {
            schema
                .execute(Request::new(query).data(ExecutionPrincipal::for_test(
                    user,
                    Scope::Operate,
                    true,
                )))
                .await
        }
        let mutation = "mutation { sendManagerMessage(input:{workflowId:\"workflow\",workflowExecutionId:\"session\",message:\"hello\",idempotencyKey:\"key\",managerSessionId:\"manager\"}) { managerMessageId } }";
        let denied = call(&schema, "other", mutation).await;
        assert_eq!(
            denied.errors[0]
                .extensions
                .as_ref()
                .unwrap()
                .get("code")
                .unwrap()
                .to_string(),
            "\"SESSION_NOT_FOUND\""
        );
        let first = call(&schema, "owner", mutation).await;
        assert!(first.errors.is_empty(), "{:?}", first.errors);
        let again = call(&schema, "owner", mutation).await;
        assert_eq!(first.data, again.data);
        let conflict = call(&schema, "owner", &mutation.replace("hello", "changed")).await;
        assert_code(&conflict, "IDEMPOTENCY_CONFLICT");
        let mismatch = call(
            &schema,
            "owner",
            &mutation
                .replace("manager\"", "other\"")
                .replace("key\"", "other-key\""),
        )
        .await;
        assert_code(&mismatch, "MANAGER_SESSION_MISMATCH");
        let escape = mutation.replace(
            "message:\"hello\"",
            "message:\"hello\",attachments:[{path:\"../outside\"}]",
        );
        let escaped = call(&schema, "owner", &escape).await;
        assert_code(&escaped, "INVALID_INPUT");
        let actions = mutation.replace(
            "message:\"hello\"",
            "message:\"hello\",actions:[{name:\"example\"}]",
        );
        assert_code(&call(&schema, "owner", &actions).await, "INVALID_INPUT");
        let source =
            first.data.clone().into_json().unwrap()["sendManagerMessage"]["managerMessageId"]
                .as_str()
                .unwrap()
                .to_owned();
        let replay = format!(
            "mutation {{ replayCommunication(input:{{workflowId:\"workflow\",workflowExecutionId:\"session\",communicationId:\"{source}\",managerSessionId:\"manager\",idempotencyKey:\"replay-key\"}}) {{ replayedCommunicationId }} }}"
        );
        let reopened_store = Arc::new(noko_store_sqlite::SqliteStore::from_database(
            schema::open(&root).unwrap(),
        ));
        let reopened_schema =
            manager_test_schema(Arc::new(Provider(reopened_store, false, calls.clone())));
        let before_replay = calls.load(Ordering::SeqCst);
        let replay_mismatch =
            replay.replace("managerSessionId:\"manager\"", "managerSessionId:\"other\"");
        assert_code(
            &call(&reopened_schema, "owner", &replay_mismatch).await,
            "MANAGER_SESSION_MISMATCH",
        );
        assert_eq!(calls.load(Ordering::SeqCst), before_replay);
        let replayed = call(&reopened_schema, "owner", &replay).await;
        assert!(replayed.errors.is_empty(), "{:?}", replayed.errors);
        assert_eq!(calls.load(Ordering::SeqCst), before_replay + 1);
        let replayed_again = call(&reopened_schema, "owner", &replay).await;
        assert!(
            replayed_again.errors.is_empty(),
            "{:?}",
            replayed_again.errors
        );
        assert_eq!(replayed.data, replayed_again.data);
        assert_eq!(calls.load(Ordering::SeqCst), before_replay + 2);
        let failed_provider: Arc<dyn ExecutionProvider> =
            Arc::new(Provider(store.clone(), true, calls.clone()));
        let failed_schema = manager_test_schema(failed_provider);
        let failed = call(
            &failed_schema,
            "owner",
            &mutation.replace("key\"", "failure-key\""),
        )
        .await;
        assert_eq!(
            failed.errors[0]
                .extensions
                .as_ref()
                .unwrap()
                .get("code")
                .unwrap()
                .to_string(),
            "\"CONTINUATION_FAILED\""
        );
        let failed_source = store
            .manager_messages(&SessionId::new("session").unwrap(), "owner")
            .unwrap()
            .last()
            .unwrap()
            .communication_id
            .to_string();
        let retry = format!(
            "mutation {{ retryCommunicationDelivery(input:{{workflowId:\"workflow\",workflowExecutionId:\"session\",communicationId:\"{failed_source}\",managerSessionId:\"manager\",idempotencyKey:\"retry-key\"}}) {{ activeDeliveryAttemptId }} }}"
        );
        let before_retry = calls.load(Ordering::SeqCst);
        let retry_mismatch =
            retry.replace("managerSessionId:\"manager\"", "managerSessionId:\"other\"");
        assert_code(
            &call(&failed_schema, "owner", &retry_mismatch).await,
            "MANAGER_SESSION_MISMATCH",
        );
        assert_eq!(calls.load(Ordering::SeqCst), before_retry);
        let retry_failed = call(&failed_schema, "owner", &retry).await;
        assert_code(&retry_failed, "CONTINUATION_FAILED");
        assert_eq!(calls.load(Ordering::SeqCst), before_retry + 1);
        let repeated_failure = call(&failed_schema, "owner", &retry).await;
        assert_code(&repeated_failure, "CONTINUATION_FAILED");
        assert_eq!(calls.load(Ordering::SeqCst), before_retry + 2);
        let retry_source = store
            .manager_messages(&SessionId::new("session").unwrap(), "owner")
            .unwrap()
            .last()
            .unwrap()
            .communication_id
            .to_string();
        let retry_again = retry
            .replace(&failed_source, &retry_source)
            .replace("retry-key", "retry-again-key");
        let retried = call(&reopened_schema, "owner", &retry_again).await;
        assert!(retried.errors.is_empty(), "{:?}", retried.errors);
        assert_eq!(calls.load(Ordering::SeqCst), before_retry + 3);
        let mut terminal = snapshot.clone();
        terminal.session_id = SessionId::new("terminal").unwrap();
        terminal.root_session_id = terminal.session_id.clone();
        terminal.status = SessionStatus::Completed;
        let source_message = store
            .manager_messages(&SessionId::new("session").unwrap(), "owner")
            .unwrap()[0]
            .clone();
        terminal.messages.push(source_message.clone());
        store
            .create_owned_snapshot(&terminal, "owner", "workflow")
            .unwrap();
        store
            .record_manager_delivery_failure(
                &terminal.session_id,
                "owner",
                source_message.communication_id.as_str(),
            )
            .unwrap();
        let terminal_result = call(
            &schema,
            "owner",
            &mutation.replace(
                "workflowExecutionId:\"session\"",
                "workflowExecutionId:\"terminal\"",
            ),
        )
        .await;
        assert_code(&terminal_result, "SESSION_TERMINAL");
        let wake_count = calls.load(Ordering::SeqCst);
        for query in [&replay, &retry] {
            let query = query
                .replace(
                    "workflowExecutionId:\"session\"",
                    "workflowExecutionId:\"terminal\"",
                )
                .replace("managerSessionId:\"manager\",", "");
            assert_code(&call(&schema, "owner", &query).await, "SESSION_TERMINAL");
            assert_eq!(calls.load(Ordering::SeqCst), wake_count);
            assert_eq!(
                store
                    .load_owned_snapshot(&terminal.session_id, "owner")
                    .unwrap()
                    .unwrap()
                    .1,
                terminal
            );
            assert!(
                store
                    .manager_messages(&terminal.session_id, "owner")
                    .unwrap()
                    .is_empty()
            );
        }
        drop(schema);
        drop(store);
        let reopened = noko_store_sqlite::SqliteStore::from_database(schema::open(&root).unwrap());
        assert_eq!(
            reopened
                .manager_messages(&SessionId::new("session").unwrap(), "owner")
                .unwrap()
                .len(),
            5
        );
        drop(reopened);
        std::fs::remove_dir_all(root).unwrap();
    }
}
