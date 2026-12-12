use std::path::PathBuf;

#[test]
fn historical_fixtures_record_admission_and_preserve_rows() {
    use noko_store_sqlite::policy::{self, SchemaProbe};
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../testdata/formal/storediff/session/migrations");
    let provenance: serde_json::Value =
        serde_json::from_slice(&std::fs::read(path.join("provenance.json")).unwrap()).unwrap();
    for generation in [2, 3, 9, 10, 11, 12, 13] {
        let name = format!("gen{generation}.sql");
        let sql = std::fs::read_to_string(path.join(&name)).unwrap();
        assert_eq!(provenance["fixtures"][&name]["immutable"], true);
        assert_eq!(
            provenance["fixtures"][&name]["sha256"],
            noko_formal_harness::manifest::sha256(sql.as_bytes())
        );
        let expected: serde_json::Value = serde_json::from_slice(
            &std::fs::read(path.join(format!("gen{generation}.expected.json"))).unwrap(),
        )
        .unwrap();
        let observation = noko_formal_harness::storediff::migration::replay_observed(&sql).unwrap();
        assert_eq!(observation.before["user_version"], generation);
        match observation.outcome {
            Ok(after) => {
                assert_eq!(after, expected, "generation {generation}");
                assert_eq!(after["user_version"], policy::CURRENT_GENERATION);
                assert!(policy::has_complete_path(
                    generation,
                    policy::CURRENT_GENERATION,
                    policy::REGISTERED_SOURCES
                ));
                assert!(!policy::decide_discard(&SchemaProbe {
                    writable: true,
                    stamped: generation,
                    has_definition_heads: false,
                    has_qualifying_legacy_table: true,
                }));
                for table in ["sessions", "payloads", "executions", "refs"] {
                    let rows = after[table].as_array().unwrap();
                    for before in observation.before[table].as_array().unwrap() {
                        assert!(
                            rows.contains(before),
                            "generation {generation} lost {table}: {before}"
                        );
                    }
                }
            }
            Err(admission) => {
                assert_eq!(expected["admission"], admission, "generation {generation}");
                assert_eq!(
                    expected["hasCompletePath"],
                    policy::has_complete_path(
                        generation,
                        policy::CURRENT_GENERATION,
                        policy::REGISTERED_SOURCES
                    )
                );
                assert_eq!(
                    expected["decideDiscard"],
                    policy::decide_discard(&SchemaProbe {
                        writable: true,
                        stamped: generation,
                        has_definition_heads: false,
                        has_qualifying_legacy_table: true,
                    })
                );
            }
        }
    }
}

#[test]
fn migration_admission_agrees_with_live_oracle() {
    use noko_formal_harness::{
        pool::OraclePool,
        protocol::{OracleReply, OracleRequest},
    };
    use noko_store_sqlite::policy::{self, SchemaProbe};
    use serde_json::json;
    let config = noko_formal_harness::config::HarnessConfig::from_pairs(
        std::env::vars().filter(|(key, _)| key.starts_with("NOKO_FORMAL_")),
    )
    .unwrap();
    if !config.live {
        return;
    }
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let oracle = if config.oracle_bin.is_relative() {
        root.join(config.oracle_bin)
    } else {
        config.oracle_bin
    };
    let pool = OraclePool::new(
        oracle,
        vec![],
        1,
        std::time::Duration::from_millis(config.timeout_ms),
    )
    .unwrap();
    let sources: Vec<_> = policy::REGISTERED_SOURCES
        .iter()
        .map(u32::to_string)
        .collect();
    for generation in [2, 3, 9, 10, 11, 12, 13] {
        for (function, args, expected) in [
            (
                "hasCompletePath",
                json!({"stamped":generation.to_string(),"target":policy::CURRENT_GENERATION.to_string(),"sources":sources}),
                policy::has_complete_path(
                    generation,
                    policy::CURRENT_GENERATION,
                    policy::REGISTERED_SOURCES,
                ),
            ),
            (
                "decideDiscard",
                json!({"writable":true,"stamped":generation.to_string(),"sources":sources,"hasDefinitionHeads":false,"hasQualifyingLegacyTable":true}),
                policy::decide_discard(&SchemaProbe {
                    writable: true,
                    stamped: generation,
                    has_definition_heads: false,
                    has_qualifying_legacy_table: true,
                }),
            ),
        ] {
            let request = OracleRequest {
                id: 0,
                module: "Core.SessionStore".into(),
                function: function.into(),
                args,
            };
            let result = match pool.request(&request).unwrap() {
                OracleReply::Ok { result, .. } => result,
                OracleReply::Err { error, .. } => panic!("oracle: {error}"),
            };
            assert_eq!(result, expected, "generation {generation}, {function}");
        }
    }
}

#[test]
fn immutable_fixture_change_is_rejected() {
    let root = tempfile::tempdir().unwrap();
    let dir = root
        .path()
        .join("testdata/formal/storediff/session/migrations");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("gen13.sql"), "original").unwrap();
    let digest = noko_formal_harness::manifest::sha256(b"original");
    std::fs::write(
        dir.join("provenance.json"),
        serde_json::json!({"fixtures":{"gen13.sql":{"immutable":true,"sha256":digest}}})
            .to_string(),
    )
    .unwrap();
    noko_formal_harness::storediff::migration::verify_immutable_fixtures(root.path()).unwrap();
    std::fs::write(dir.join("gen13.sql"), "changed").unwrap();
    assert!(
        noko_formal_harness::storediff::migration::verify_immutable_fixtures(root.path()).is_err()
    );
    assert!(
        noko_formal_harness::manifest::verify_manifest(root.path())
            .unwrap_err()
            .contains("immutable migration fixture changed")
    );
}

mod git_recovery {
    use std::{path::PathBuf, time::Duration};

    use chrono::Utc;
    use noko_formal_harness::{
        pool::OraclePool,
        protocol::{OracleReply, OracleRequest},
    };
    use noko_session::{
        ExecutionId, ExecutionStatus, GitAttemptRequest, GitDisposition, GitRoute, SessionId,
        SessionSnapshot, SessionStatus, StepExecution,
    };
    use noko_store_sqlite::{git_lineage, session::SqliteStore};
    use noko_workflow::model::{
        WorkflowId,
        ids::{NodeId, StepId},
    };
    use serde_json::{Value, json};

    fn fixture() -> (SessionSnapshot, GitAttemptRequest) {
        let id = SessionId::new("session").unwrap();
        let execution = ExecutionId::new("execution").unwrap();
        let now = Utc::now();
        let snapshot = SessionSnapshot {
            session_id: id.clone(),
            root_session_id: id.clone(),
            parent_session_id: None,
            workflow_id: WorkflowId::new("workflow").unwrap(),
            status: SessionStatus::Running,
            failure_kind: None,
            current_step_id: Some(StepId::new("step").unwrap()),
            created_at: now,
            updated_at: now,
            executions: vec![StepExecution {
                execution_id: execution.clone(),
                step_id: StepId::new("step").unwrap(),
                node_id: NodeId::new("node").unwrap(),
                attempt: 1,
                status: ExecutionStatus::Running,
                failure_kind: None,
                failure_reason: None,
                input_snapshot: json!({}),
                accepted_output: None,
                output_digest: None,
                started_at: now,
                completed_at: None,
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
        let request = GitAttemptRequest {
            session_id: id,
            execution_id: execution,
            workflow_id: "workflow".into(),
            step_id: "step".into(),
            node_id: "node".into(),
            route: GitRoute::Commit,
            capability_digest: "a".repeat(64),
        };
        (snapshot, request)
    }

    fn query(pool: &OraclePool, function: &str, args: Value) -> Value {
        let req = OracleRequest {
            id: 1,
            module: "Core.SessionStore".into(),
            function: function.into(),
            args,
        };
        match pool.request(&req).unwrap() {
            OracleReply::Ok { result, .. } => result,
            OracleReply::Err { error, .. } => panic!("oracle: {error}"),
        }
    }

    #[test]
    fn git_recovery_matches_live_oracle() {
        let config = noko_formal_harness::config::HarnessConfig::from_pairs(
            std::env::vars().filter(|(k, _)| k.starts_with("NOKO_FORMAL_")),
        )
        .unwrap();
        if !config.live {
            return;
        }
        let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..");
        let oracle = if config.oracle_bin.is_relative() {
            root.join(config.oracle_bin)
        } else {
            config.oracle_bin
        };
        let pool = OraclePool::new(oracle, vec![], 1, Duration::from_secs(30)).unwrap();
        for case in ["root", "nonroot", "stale", "binding"] {
            let dir = tempfile::tempdir().unwrap();
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
                    .unwrap();
            }
            let db = noko_store_sqlite::schema::open(&dir.path().canonicalize().unwrap()).unwrap();
            let store = SqliteStore::from_database(db);
            let (snapshot, request) = fixture();
            store
                .create_owned_snapshot(&snapshot, "owner", "workflow")
                .unwrap();
            store.transaction(|tx| {
            let record = git_lineage::stage(tx, &request, "owner").unwrap();
            assert_eq!(git_lineage::reentry(tx, &request, "owner").unwrap(), record);
            let mut supplied = record.clone();
            if case == "binding" { supplied.binding.capability_digest = "b".repeat(64); }
            let mut expected = snapshot.clone();
            if case == "nonroot" { expected.root_session_id = SessionId::new("other").unwrap(); }
            let adopted = git_lineage::adopt_recovery(tx, &supplied, &expected, "owner", "workflow", None, "1").is_ok();
            assert_eq!(adopted, matches!(case, "root" | "stale"));
            let (owner, workflow, execution, capability): (String, String, String, String) = tx.connection().query_row(
                "SELECT owner,workflow_id,execution_id,capability_digest FROM workflow_git_attempts WHERE session_id='session'", [], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?))) .unwrap();
            let persisted = json!({"owner":owner,"rootRun":snapshot.root_session_id.as_str(),"revision":workflow,"execution":execution,"capability":capability});
            let requested = json!({"owner":"owner","rootRun":snapshot.root_session_id.as_str(),"revision":supplied.binding.workflow_id,"execution":supplied.binding.execution_id.as_str(),"capability":supplied.binding.capability_digest});
            let live_claim: Option<String> = tx.connection().query_row("SELECT generation FROM workflow_session_claims WHERE session_id='session' AND phase='active'", [], |r| r.get(0)).ok();
            let generation = if case == "stale" { "2" } else { "1" };
            let admitted = query(&pool, "admitsGitRecovery", json!({"rootRun":expected.session_id == expected.root_session_id && expected.parent_session_id.is_none(),"liveClaim":live_claim,"requestedClaim":generation,"persisted":persisted,"requested":requested}));
            let mut next = snapshot.clone();
            next.executions[0].status = ExecutionStatus::Failed;
            let settled = if adopted { git_lineage::settle_adopted(tx, &supplied, "owner", &snapshot, &next, &GitDisposition::NoEffect, generation).is_ok() } else { false };
            assert_eq!(admitted, json!(settled), "{case}");
            let decision = query(&pool, "decideGitRecovery", json!({"admitted":admitted,"evidence":{"kind":"checkedNoEffect","fields":{}}}));
            assert_eq!(decision["kind"], if settled { "settleNoEffect" } else { "retainAttempt" }, "{case}");
            let state: String = tx.connection().query_row("SELECT state FROM workflow_git_attempts WHERE session_id='session'", [], |r| r.get(0)).unwrap();
            assert_eq!(state, if settled { "no_effect" } else { "staged" }, "{case}");
            Ok(())
        }).unwrap();
        }
    }
}
