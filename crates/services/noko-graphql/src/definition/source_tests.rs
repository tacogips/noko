use super::host::{DefinitionHostPolicy, PinnedDefinitionAuthority};
use super::*;
use async_graphql::{EmptySubscription, Request, Schema};
use std::{collections::BTreeMap, os::unix::fs::PermissionsExt};

struct OneFileExporter;
impl noko_registry::definition::service::AtomicSourceExporter for OneFileExporter {
    fn replace_authored(
        &self,
        source: &noko_fsafe::Root,
        files: &[noko_registry::definition::service::ExportFile],
    ) -> Result<(), noko_registry::definition::service::ExportError> {
        if files.len() != 1 || files[0].path != "workflow.json" {
            return Err(noko_registry::definition::service::ExportError::Invalid);
        }
        source.write_atomic("workflow.json", files[0].content.as_bytes(), 0o600)?;
        Ok(())
    }
}

struct Policy;
impl DefinitionHostPolicy for Policy {
    fn authorize(&self, _: &DefinitionPrincipal, workflow: &str) -> bool {
        workflow == "demo"
    }
    fn project(&self, _: &DefinitionPrincipal, document: &Value) -> Option<Value> {
        Some(document.clone())
    }
    fn project_audit(&self, _: &DefinitionPrincipal, _: &str, _: &str) -> Option<(String, String)> {
        Some(("redacted-actor".into(), "redacted-reason".into()))
    }
}

#[tokio::test]
async fn source_import_export_reopens_and_fences_access() {
    let path =
        std::env::temp_dir().join(format!("noko-definition-source-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&path).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = path.canonicalize().unwrap();
    let source = path.join("source");
    let database = path.join("database");
    std::fs::create_dir(&source).unwrap();
    std::fs::create_dir(&database).unwrap();
    std::fs::set_permissions(&source, std::fs::Permissions::from_mode(0o700)).unwrap();
    std::fs::set_permissions(&database, std::fs::Permissions::from_mode(0o700)).unwrap();
    let workflow = r#"{"id":"demo","nodeRegistry":[]}"#;
    std::fs::write(source.join("workflow.json"), workflow).unwrap();
    std::fs::write(source.join("unrelated.txt"), "preserved").unwrap();
    let principal = DefinitionPrincipal {
        id: "operator".into(),
        scope: Scope::Operate,
    };
    let store = Arc::new(SqliteStore::from_database(
        noko_store_sqlite::schema::open(&database).unwrap(),
    ));
    let provider = Arc::new(DefinitionProvider::new(
        Arc::clone(&store),
        Arc::new(PinnedDefinitionAuthority::new(
            Arc::new(noko_fsafe::Root::open(&path, true, None).unwrap()),
            BTreeMap::from([("demo".into(), "source".into())]),
            Arc::new(Policy),
            4096,
        )),
    ));
    let schema = Schema::build(
        DefinitionQuery(Arc::clone(&provider)),
        DefinitionMutation(provider),
        EmptySubscription,
    )
    .finish();
    let import = "mutation { importWorkflowDefinition(input: {workflowName: \"demo\"}) { outcome version {versionId revision} } }";
    let seeded = schema
        .execute(Request::new(import).data(principal.clone()))
        .await;
    assert!(seeded.errors.is_empty(), "{:?}", seeded.errors);
    assert!(seeded.data.to_string().contains("seeded"));
    let export = "mutation { exportWorkflowDefinition(input: {workflowName: \"demo\"}) { files {path content} wroteToSource } }";
    let exported = schema
        .execute(Request::new(export).data(principal.clone()))
        .await;
    assert!(exported.errors.is_empty(), "{:?}", exported.errors);
    assert!(exported.data.to_string().contains("workflow.json"));
    let denied_write = "mutation { exportWorkflowDefinition(input: {workflowName: \"demo\", writeToSource: true}) { wroteToSource } }";
    assert!(
        !schema
            .execute(Request::new(denied_write).data(principal.clone()))
            .await
            .errors
            .is_empty()
    );
    let (head, revision) = store
        .transaction(|tx| {
            Ok((
                history::head(tx, "demo")?.unwrap(),
                history::revision(tx, "demo")?,
            ))
        })
        .unwrap();
    let patch = r#"[{"op":"add","path":"/workflow.json/description","value":"synthetic"}]"#;
    let patch_literal = serde_json::to_string(patch).unwrap();
    let edit = format!(
        "mutation {{ updateWorkflowDefinition(input: {{workflowName: \"demo\", expectedVersionId: \"{head}\", expectedRevision: {revision}, patchJson: {patch_literal}}}) {{ version {{versionId revision documentJson}} }} }}"
    );
    let edited = schema
        .execute(Request::new(edit).data(principal.clone()))
        .await;
    assert!(edited.errors.is_empty(), "{:?}", edited.errors);
    assert!(edited.data.to_string().contains("synthetic"));
    let committed = store
        .transaction(|tx| history::revision(tx, "demo"))
        .unwrap();
    assert_eq!(
        edited.data.into_json().unwrap()["updateWorkflowDefinition"]["version"]["revision"],
        committed
    );
    let write_authority = PinnedDefinitionAuthority::new(
        Arc::new(noko_fsafe::Root::open(&path, true, None).unwrap()),
        BTreeMap::from([("demo".into(), "source".into())]),
        Arc::new(Policy),
        4096,
    )
    .with_exporter("demo", Arc::new(OneFileExporter))
    .unwrap();
    let write_provider = Arc::new(DefinitionProvider::new(
        Arc::clone(&store),
        Arc::new(write_authority),
    ));
    let write_schema = Schema::build(
        DefinitionQuery(Arc::clone(&write_provider)),
        DefinitionMutation(write_provider),
        EmptySubscription,
    )
    .finish();
    let written = write_schema
        .execute(Request::new(denied_write).data(principal.clone()))
        .await;
    assert!(written.errors.is_empty(), "{:?}", written.errors);
    assert!(written.data.to_string().contains("true"));
    assert!(
        std::fs::read_to_string(source.join("workflow.json"))
            .unwrap()
            .contains("synthetic")
    );
    assert_eq!(
        std::fs::read_to_string(source.join("unrelated.txt")).unwrap(),
        "preserved"
    );
    let reader = DefinitionPrincipal {
        id: "reader".into(),
        scope: Scope::Read,
    };
    assert!(
        !write_schema
            .execute(Request::new(denied_write).data(reader))
            .await
            .errors
            .is_empty()
    );
    drop(write_schema);
    let (head, revision) = store
        .transaction(|tx| {
            Ok((
                history::head(tx, "demo")?.unwrap(),
                history::revision(tx, "demo")?,
            ))
        })
        .unwrap();
    let undo = format!(
        "mutation {{ undoWorkflowDefinition(input: {{workflowName: \"demo\", expectedVersionId: \"{head}\", expectedRevision: {revision}, reason: \"synthetic undo\"}}) {{ version {{versionId}} }} }}"
    );
    let undone = schema
        .execute(Request::new(undo).data(principal.clone()))
        .await;
    assert!(undone.errors.is_empty(), "{:?}", undone.errors);
    let audit_record = store
        .transaction(|tx| history::audit_records(tx, "demo", 1))
        .unwrap()
        .remove(0);
    assert_eq!(audit_record.operation, "undo");
    assert_eq!(audit_record.reason, "synthetic undo");
    assert!(audit_record.created_at.is_some());
    let diff_query =
        "{ workflowDefinitionDiff(workflowName: \"demo\", againstFile: true) { path after } }";
    let diff = schema
        .execute(Request::new(diff_query).data(principal.clone()))
        .await;
    assert!(diff.errors.is_empty(), "{:?}", diff.errors);
    assert!(diff.data.to_string().contains("synthetic"));
    let invalid_scope =
        "{ workflowDefinition(workflowName: \"demo\", storeScope: \"other\") { versionId } }";
    assert!(
        !schema
            .execute(Request::new(invalid_scope).data(principal.clone()))
            .await
            .errors
            .is_empty()
    );
    let history_query = "{ workflowDefinitionHistory(workflowName: \"demo\", limit: 2) { actor reason operation retained } }";
    let audit = schema
        .execute(Request::new(history_query).data(principal.clone()))
        .await;
    assert!(audit.errors.is_empty(), "{:?}", audit.errors);
    assert!(audit.data.to_string().contains("redacted-actor"));
    assert!(!audit.data.to_string().contains("operator"));
    let invalid_limit =
        "{ workflowDefinitionHistory(workflowName: \"demo\", limit: 1001) { actor } }";
    assert!(
        !schema
            .execute(Request::new(invalid_limit).data(principal.clone()))
            .await
            .errors
            .is_empty()
    );
    let unsupported =
        "{ workflowDefinitionHistory(workflowName: \"demo\", nodeId: \"node\") { actor } }";
    assert!(
        !schema
            .execute(Request::new(unsupported).data(principal.clone()))
            .await
            .errors
            .is_empty()
    );
    let (old_head, old_revision) = store
        .transaction(|tx| {
            Ok((
                history::head(tx, "demo")?.unwrap(),
                history::revision(tx, "demo")?,
            ))
        })
        .unwrap();
    let force = format!(
        "mutation {{ importWorkflowDefinition(input: {{workflowName: \"demo\", force: true, expectedVersionId: \"{old_head}\", expectedRevision: {old_revision}, reason: \"refresh\", historyRetention: 0}}) {{ outcome version {{versionId revision}} }} }}"
    );
    let imported = schema
        .execute(Request::new(force).data(principal.clone()))
        .await;
    assert!(imported.errors.is_empty(), "{:?}", imported.errors);
    assert!(imported.data.to_string().contains("forceUpdated"));
    assert!(
        store
            .transaction(|tx| history::reconstruct_for(tx, "demo", old_head))
            .is_err()
    );
    let out_of_range = "mutation { importWorkflowDefinition(input: {workflowName: \"demo\", historyRetention: 10001}) { outcome } }";
    assert!(
        !schema
            .execute(Request::new(out_of_range).data(principal.clone()))
            .await
            .errors
            .is_empty()
    );
    let denied = schema
        .execute(Request::new(import).data(DefinitionPrincipal {
            id: "reader".into(),
            scope: Scope::Read,
        }))
        .await;
    assert!(!denied.errors.is_empty());
    let invalid =
        "mutation { importWorkflowDefinition(input: {workflowName: \"../demo\"}) { outcome } }";
    assert!(
        !schema
            .execute(Request::new(invalid).data(principal.clone()))
            .await
            .errors
            .is_empty()
    );
    let stale = "mutation { importWorkflowDefinition(input: {workflowName: \"demo\", force: true, expectedVersionId: \"999\", expectedRevision: 0, reason: \"test\"}) { outcome } }";
    assert!(
        !schema
            .execute(Request::new(stale).data(principal))
            .await
            .errors
            .is_empty()
    );
    drop(schema);
    drop(store);
    let reopened = SqliteStore::from_database(noko_store_sqlite::schema::open(&database).unwrap());
    let saved = reopened
        .transaction(|tx| {
            let id = history::head(tx, "demo")?.unwrap();
            history::reconstruct_for(tx, "demo", id)
        })
        .unwrap();
    assert!(
        saved["authoredFiles"]["workflow.json"]
            .as_str()
            .unwrap()
            .contains("synthetic")
    );
    drop(reopened);
    std::fs::remove_dir_all(path).unwrap();
}
