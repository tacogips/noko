use super::*;
use async_graphql::{EmptySubscription, Request, Schema};
use serde_json::json;

struct Authority;
impl DefinitionAuthority for Authority {
    fn resolve(&self, _: &DefinitionPrincipal, name: &str) -> Option<String> {
        match name {
            "safe" => Some("host-owned-key".into()),
            "other" => Some("other-key".into()),
            _ => None,
        }
    }
    fn project(&self, _: &DefinitionPrincipal, value: &Value) -> Option<Value> {
        let mut value = value.clone();
        value.as_object_mut()?.remove("secret");
        Some(value)
    }
    fn validate(&self, _: &str, value: &Value) -> bool {
        value.get("name").and_then(Value::as_str).is_some()
    }
    fn edit(&self, _: &str, value: &Value, edit: DefinitionEdit<'_>) -> Option<Value> {
        let mut value = value.clone();
        match edit {
            DefinitionEdit::Patch(text) => {
                value["name"] = serde_json::from_str(text).ok()?;
            }
            DefinitionEdit::Prompt {
                node_id,
                field,
                text,
            } => {
                if node_id != "node" || field != "prompt" {
                    return None;
                }
                value["prompt"] = json!(text);
            }
        }
        Some(value)
    }
}

#[tokio::test]
async fn fixture_fences_and_projects_real_history() {
    use std::os::unix::fs::PermissionsExt;
    let path = std::env::temp_dir().join(format!(
        "noko-definition-{}-{:?}",
        std::process::id(),
        std::thread::current().id()
    ));
    std::fs::create_dir_all(&path).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = path.canonicalize().unwrap();
    let store = Arc::new(SqliteStore::from_database(
        noko_store_sqlite::schema::open(&path).unwrap(),
    ));
    let first = store
        .immediate_transaction(|tx| {
            history::commit_if_head(
                tx,
                "host-owned-key",
                None,
                &json!({"name":"one","secret":"private"}),
            )
        })
        .unwrap();
    let other = store
        .immediate_transaction(|tx| {
            history::commit_if_head(
                tx,
                "other-key",
                None,
                &json!({"name":"other","secret":"other-private"}),
            )
        })
        .unwrap();
    let provider = Arc::new(DefinitionProvider::new(
        Arc::clone(&store),
        Arc::new(Authority),
    ));
    let schema = Schema::build(
        DefinitionQuery(Arc::clone(&provider)),
        DefinitionMutation(provider),
        EmptySubscription,
    )
    .finish();
    let principal = DefinitionPrincipal {
        id: "alice".into(),
        scope: Scope::Operate,
    };
    let response = schema.execute(Request::new("{ workflowDefinition(workflowName: \"safe\") { versionId revision documentJson } }").data(principal.clone())).await;
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    assert!(!response.data.to_string().contains("private"));
    let mutation = format!(
        "mutation {{ updateWorkflowDefinition(input: {{ workflowName: \"safe\", expectedVersionId: \"{first}\", expectedRevision: 1, patchJson: \"\\\"two\\\"\" }}) {{ version {{ versionId revision documentJson }} }} }}"
    );
    let result = schema
        .execute(Request::new(&mutation).data(principal.clone()))
        .await;
    assert!(result.errors.is_empty(), "{:?}", result.errors);
    let stale = schema
        .execute(Request::new(&mutation).data(principal.clone()))
        .await;
    assert!(!stale.errors.is_empty());
    let denied = schema
        .execute(Request::new(&mutation).data(DefinitionPrincipal {
            id: "reader".into(),
            scope: Scope::Read,
        }))
        .await;
    assert!(!denied.errors.is_empty());
    let unchanged_revision = store
        .transaction(|tx| history::revision(tx, "host-owned-key"))
        .unwrap();
    assert_eq!(unchanged_revision, 2);
    let invalid = format!(
        "mutation {{ updateWorkflowDefinition(input: {{ workflowName: \"safe\", expectedVersionId: \"{}\", expectedRevision: 2, patchJson: \"null\" }}) {{ version {{ versionId }} }} }}",
        store
            .transaction(|tx| history::head(tx, "host-owned-key"))
            .unwrap()
            .unwrap()
    );
    assert!(
        !schema
            .execute(Request::new(invalid).data(principal.clone()))
            .await
            .errors
            .is_empty()
    );
    assert_eq!(
        store
            .transaction(|tx| history::revision(tx, "host-owned-key"))
            .unwrap(),
        2
    );
    let cross = format!(
        "{{ workflowDefinition(workflowName: \"safe\", versionId: \"{other}\") {{ documentJson }} }}"
    );
    assert!(
        !schema
            .execute(Request::new(cross).data(principal.clone()))
            .await
            .errors
            .is_empty()
    );
    let cross_diff = format!(
        "{{ workflowDefinitionDiff(workflowName: \"safe\", fromVersionId: \"{first}\", toVersionId: \"{other}\") {{ path }} }}"
    );
    assert!(
        !schema
            .execute(Request::new(cross_diff).data(principal.clone()))
            .await
            .errors
            .is_empty()
    );
    let current = store
        .transaction(|tx| history::head(tx, "host-owned-key"))
        .unwrap()
        .unwrap();
    let diff = format!(
        "{{ workflowDefinitionDiff(workflowName: \"safe\", fromVersionId: \"{first}\", toVersionId: \"{current}\") {{ path before after }} }}"
    );
    let response = schema
        .execute(Request::new(diff).data(principal.clone()))
        .await;
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    assert!(response.data.to_string().contains("/name"));
    assert!(!response.data.to_string().contains("private"));
    let undo = format!(
        "mutation {{ undoWorkflowDefinition(input: {{ workflowName: \"safe\", expectedVersionId: \"{current}\", expectedRevision: 2 }}) {{ version {{ versionId revision }} }} }}"
    );
    assert!(
        schema
            .execute(Request::new(undo).data(principal.clone()))
            .await
            .errors
            .is_empty()
    );
    let stale_aba = schema
        .execute(Request::new(&mutation).data(principal))
        .await;
    assert!(!stale_aba.errors.is_empty());
    drop(schema);
    drop(store);
    std::fs::remove_dir_all(path).unwrap();
}
