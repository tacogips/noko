#![cfg(unix)]

use noko_sqlitex::turso::params;
use std::{fs, os::unix::fs::DirBuilderExt, path::PathBuf, sync::Arc};

use async_graphql::{EmptySubscription, Request, Schema, Variables};
use noko_graphql::{
    Scope,
    routine::{RoutineMutation, RoutinePrincipal, RoutineProvider, RoutineQuery},
};
use noko_routine::RoutineRecord;
use noko_store_sqlite::{SqliteStore, routine, schema};
use serde_json::{Value, json};

type RoutineSchema = Schema<RoutineQuery, RoutineMutation, EmptySubscription>;

const CREATE: &str = r#"
    mutation {
        createRoutine(input: {
            name: "Fixture", task: "Fixture task", every: "1h",
            workflowName: "fixture/workflow", botId: "fixture-bot"
        }) { accepted routine { routineId status botId sourceId bindingId } }
    }
"#;

struct Fixture {
    root: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let root = std::env::temp_dir()
            .canonicalize()
            .unwrap()
            .join(format!("noko-routine-{}", uuid::Uuid::new_v4()));
        fs::DirBuilder::new().mode(0o700).create(&root).unwrap();
        Self { root }
    }

    fn store(&self) -> SqliteStore {
        SqliteStore::from_database(schema::open(&self.root).unwrap())
    }

    fn mount(&self) -> RoutineSchema {
        let provider = Arc::new(RoutineProvider::new(
            Arc::new(self.store()),
            self.root.join("events"),
            self.root.to_str().unwrap().to_owned(),
            None,
            Some(Arc::new(|id| id == "fixture-bot")),
        ));
        Schema::build(
            RoutineQuery(Arc::clone(&provider)),
            RoutineMutation(provider),
            EmptySubscription,
        )
        .finish()
    }

    fn row(&self, id: &str) -> Option<RoutineRecord> {
        self.store().transaction(|tx| routine::get(tx, id)).unwrap()
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn request(document: &str, id: &str, scope: Scope, machine: bool, authenticated: bool) -> Request {
    Request::new(document)
        .variables(Variables::from_json(json!({"id": id})))
        .data(noko_graphql::registry::RegistryPrincipal {
            id: "fixture-owner".into(),
            locally_trusted: false,
            authoring: false,
        })
        .data(noko_graphql::console::ConsolePrincipal {
            authenticated,
            scope,
        })
        .data(RoutinePrincipal {
            scope,
            machine,
            authenticated,
        })
}

async fn success(schema: &RoutineSchema, request: Request) -> Value {
    let response = schema.execute(request).await;
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    response.data.into_json().unwrap()
}

async fn denied(schema: &RoutineSchema, request: Request, code: &str) {
    let response = schema.execute(request).await;
    assert_eq!(response.errors.len(), 1, "{:?}", response.errors);
    assert_eq!(
        response.errors[0]
            .extensions
            .as_ref()
            .and_then(|ext| ext.get("code")),
        Some(&async_graphql::Value::from(code))
    );
    if code == "INVALID_ROUTINE" {
        assert_eq!(
            response.errors[0].message,
            "Remote routines use server-managed stores"
        );
    }
}

#[tokio::test]
async fn foreign_and_unowned_routines_are_hidden_before_limit_and_mutation() {
    let fixture = Fixture::new();
    let schema = fixture.mount();
    let created = success(&schema, request(CREATE, "", Scope::Operate, false, true)).await;
    let id = created["createRoutine"]["routine"]["routineId"]
        .as_str()
        .unwrap();
    let mut row = fixture.row(id).unwrap();
    fixture
        .store()
        .immediate_transaction(|tx| {
            routine::delete(tx, id)?;
            row.id = "0-unowned".into();
            routine::create(tx, &row)?;
            row.id = "a-foreign".into();
            routine::create_with_owner(tx, &row, "other")?;
            row.id = "b-owned".into();
            routine::create_with_owner(tx, &row, "fixture-owner")
        })
        .unwrap();
    let result = success(
        &schema,
        request(
            "{ routines(filter: { limit: 1 }) { routines { routineId } } }",
            "",
            Scope::Read,
            false,
            true,
        ),
    )
    .await;
    assert_eq!(result["routines"]["routines"][0]["routineId"], "b-owned");
    let read = "query($id: String!) { routine(routineId: $id) { routine { routineId } } }";
    for (id, scope, owner) in [
        ("b-owned", Scope::Read, "fixture-owner"),
        ("a-foreign", Scope::Operate, "other"),
        ("0-unowned", Scope::Admin, "admin"),
        ("a-foreign", Scope::Admin, "admin"),
        ("b-owned", Scope::Admin, "admin"),
    ] {
        let response = success(
            &schema,
            request(read, id, scope, false, true).data(noko_graphql::registry::RegistryPrincipal {
                id: owner.into(),
                locally_trusted: false,
                authoring: false,
            }),
        )
        .await;
        assert_eq!(response["routine"]["routine"]["routineId"], id);
    }
    for id in ["0-unowned", "a-foreign"] {
        let before = fixture.row(id).unwrap();
        for query in [
            "query($id: String!) { routine(routineId: $id) { routine { routineId } } }",
            "mutation($id: String!) { setRoutineStatus(input: { routineId: $id, status: DISABLED }) { accepted } }",
            "mutation($id: String!) { deleteRoutine(input: { routineId: $id }) { accepted } }",
            "mutation($id: String!) { completeRoutine(input: { routineId: $id }) { accepted } }",
            "mutation($id: String!) { setRoutineOverlapPolicy(input: { routineId: $id, overlapPolicy: skip }) { accepted } }",
        ] {
            let response = schema
                .execute(request(query, id, Scope::Operate, false, true))
                .await;
            assert_eq!(response.errors.len(), 1, "{query}: {:?}", response.errors);
            assert_eq!(
                response.errors[0]
                    .extensions
                    .as_ref()
                    .and_then(|e| e.get("code")),
                Some(&async_graphql::Value::from("INVALID_ROUTINE")),
                "{query}: {:?}",
                response.errors
            );
            assert_eq!(fixture.row(id), Some(before.clone()), "{query}");
        }
    }
}

#[tokio::test]
async fn routine_mutations_commit_records_and_events_across_schema_reopens() {
    let fixture = Fixture::new();
    let schema = fixture.mount();
    let created = success(&schema, request(CREATE, "", Scope::Operate, false, true)).await;
    assert_eq!(created["createRoutine"]["accepted"], true);
    let created = &created["createRoutine"]["routine"];
    let id = created["routineId"].as_str().unwrap();
    assert_eq!(created["status"], "ACTIVE");
    assert_eq!(created["botId"], "fixture-bot");
    assert_eq!(
        fixture.row(id).unwrap().bot_id.as_deref(),
        Some("fixture-bot")
    );
    let source = fixture.root.join(format!("events/sources/{id}-cron.json"));
    let binding = fixture
        .root
        .join(format!("events/bindings/{id}-binding.json"));
    let read_event = |path| serde_json::from_slice::<Value>(&fs::read(path).unwrap()).unwrap();
    assert_eq!(read_event(&source)["enabled"], true);
    assert_eq!(
        read_event(&binding)["routineStoreRoot"],
        fixture.root.to_str().unwrap()
    );
    drop(schema);

    let schema = fixture.mount();
    let read = |doc| request(doc, id, Scope::Read, false, true);
    let write = |doc| request(doc, id, Scope::Operate, false, true);
    let query = success(
        &schema,
        read("query ($id: String!) { routine(routineId: $id) { routine { routineId status } } }"),
    )
    .await;
    assert_eq!(query["routine"]["routine"]["routineId"], id);

    let status = success(
        &schema,
        write("mutation ($id: String!) { setRoutineStatus(input: {routineId: $id, status: DISABLED}) { routine { status } } }"),
    )
    .await;
    assert_eq!(status["setRoutineStatus"]["routine"]["status"], "DISABLED");
    assert_eq!(read_event(&source)["enabled"], false);
    assert_eq!(read_event(&binding)["enabled"], false);

    let overlap = success(
        &schema,
        write("mutation ($id: String!) { setRoutineOverlapPolicy(input: {routineId: $id, overlapPolicy: queue, maxQueuedRuns: 2}) { routine { overlapPolicy maxQueuedRuns } } }"),
    )
    .await;
    assert_eq!(
        overlap["setRoutineOverlapPolicy"]["routine"],
        json!({"overlapPolicy": "queue", "maxQueuedRuns": 2})
    );
    assert_eq!(
        fixture.row(id).unwrap().overlap.unwrap().max_queued_runs,
        Some(2)
    );
    assert_eq!(read_event(&binding)["overlapPolicy"], "queue");

    let completed = success(
        &schema,
        write("mutation ($id: String!) { completeRoutine(input: {routineId: $id, note: \"Fixture done\"}) { routine { status completedAt completionNote runCount lastRunAt } } }"),
    )
    .await;
    assert_eq!(
        completed["completeRoutine"]["routine"]["status"],
        "COMPLETED"
    );
    assert_eq!(
        fixture.row(id).unwrap().status,
        noko_routine::RoutineStatus::Completed
    );
    let completed = &completed["completeRoutine"]["routine"];
    assert_eq!(completed["completionNote"], "Fixture done");
    assert_eq!(completed["runCount"], 0);
    assert_eq!(completed["lastRunAt"], Value::Null);
    let saved = fixture.row(id).unwrap();
    assert_eq!(saved.completed_at, Some(saved.updated_at));
    assert_eq!(completed["completedAt"], saved.updated_at.to_rfc3339());
    assert_eq!(saved.completion_note.as_deref(), Some("Fixture done"));
    let listed = success(
        &schema,
        read("{ routines(filter: {status: COMPLETED, workflowName: \"fixture/workflow\", limit: 1}) { routines { routineId } } }"),
    )
    .await;
    assert_eq!(listed["routines"]["routines"], json!([{"routineId": id}]));
    drop(schema);

    let schema = fixture.mount();
    let resumed = success(
        &schema,
        write("mutation ($id: String!) { setRoutineStatus(input: {routineId: $id, status: ACTIVE}) { routine { status completedAt completionNote } } }"),
    )
    .await;
    assert_eq!(
        resumed["setRoutineStatus"]["routine"],
        json!({"status":"ACTIVE", "completedAt":null, "completionNote":null})
    );
    let resumed = fixture.row(id).unwrap();
    assert_eq!(resumed.completed_at, None);
    assert_eq!(resumed.completion_note, None);
    assert_eq!(read_event(&binding)["enabled"], true);

    let deleted = success(
        &schema,
        write("mutation ($id: String!) { deleteRoutine(input: {routineId: $id}) { accepted } }"),
    )
    .await;
    assert_eq!(deleted["deleteRoutine"]["accepted"], true);
    drop(schema);
    assert!(fixture.row(id).is_none());
    assert!(!source.exists());
    assert!(!binding.exists());
}

#[tokio::test]
async fn restricted_transport_admits_only_authenticated_server_owned_create() {
    let fixture = Fixture::new();
    let schema = fixture.mount();
    denied(
        &schema,
        request(CREATE, "", Scope::Operate, true, false),
        "UNAUTHENTICATED",
    )
    .await;
    denied(
        &schema,
        request(CREATE, "", Scope::Read, true, true),
        "FORBIDDEN",
    )
    .await;
    for root in ["eventRoot", "routineStoreRoot"] {
        let document = CREATE.replace("name:", &format!("{root}: \"/caller-root\", name:"));
        denied(
            &schema,
            request(&document, "", Scope::Operate, true, true),
            "INVALID_ROUTINE",
        )
        .await;
    }
    assert!(!fixture.root.join("events").exists());
    let created = success(&schema, request(CREATE, "", Scope::Operate, true, true)).await;
    let id = created["createRoutine"]["routine"]["routineId"]
        .as_str()
        .unwrap();
    let before = fixture.row(id).unwrap();
    for document in [
        "{ routines { routines { routineId } } }",
        "query ($id: String!) { routine(routineId: $id) { routine { routineId } } }",
        "mutation ($id: String!) { completeRoutine(input: {routineId: $id}) { accepted } }",
        "mutation ($id: String!) { setRoutineStatus(input: {routineId: $id, status: DISABLED}) { accepted } }",
        "mutation ($id: String!) { setRoutineOverlapPolicy(input: {routineId: $id, overlapPolicy: skip}) { accepted } }",
        "mutation ($id: String!) { deleteRoutine(input: {routineId: $id}) { accepted } }",
    ] {
        denied(
            &schema,
            request(document, id, Scope::Admin, true, true),
            "ROUTINE_UNAVAILABLE",
        )
        .await;
    }
    assert_eq!(fixture.row(id), Some(before));
}

#[tokio::test]
async fn routine_completion_uses_durable_authenticated_owner() {
    use noko_graphql::{console::ConsolePrincipal, registry::RegistryPrincipal};
    use noko_registry::routine::Activator;
    struct OwnerActivator;
    impl Activator for OwnerActivator {
        fn deactivate(&self, _: &str) -> Result<(), String> {
            Err("missing request identity".into())
        }
        fn authorize_owned_deactivation(
            &self,
            _: &str,
            principal: &str,
            owner: Option<&str>,
        ) -> Result<(), String> {
            if owner == Some(principal) {
                Ok(())
            } else {
                Err("foreign owner".into())
            }
        }
        fn deactivate_owned(
            &self,
            workflow: &str,
            principal: &str,
            owner: Option<&str>,
        ) -> Result<(), String> {
            self.authorize_owned_deactivation(workflow, principal, owner)
        }
    }
    let fixture = Fixture::new();
    let provider = Arc::new(RoutineProvider::new(
        Arc::new(fixture.store()),
        fixture.root.join("events"),
        fixture.root.to_str().unwrap().into(),
        Some(Arc::new(OwnerActivator)),
        None,
    ));
    let schema = Schema::build(
        RoutineQuery(provider.clone()),
        RoutineMutation(provider),
        EmptySubscription,
    )
    .finish();
    let authenticated = |query: &str, id: &str| {
        request(query, "", Scope::Operate, false, true)
            .data(RegistryPrincipal {
                id: id.into(),
                locally_trusted: false,
                authoring: false,
            })
            .data(ConsolePrincipal {
                authenticated: true,
                scope: Scope::Operate,
            })
    };
    let create = r#"mutation { createRoutine(input: {name: "Owned", task: "Task", every: "1h", workflowName: "flow", deactivateWorkflowOnCompletion: true}) { routine { routineId } } }"#;
    let response = success(&schema, authenticated(create, "alice")).await;
    let id = response["createRoutine"]["routine"]["routineId"]
        .as_str()
        .unwrap();
    assert_eq!(
        fixture
            .store()
            .transaction(|tx| routine::owner(tx, id))
            .unwrap()
            .as_deref(),
        Some("alice")
    );
    fixture.store().immediate_transaction(|tx| {
        tx.connection().execute("UPDATE routines SET record = json_set(record, '$.origin', json_object('source', 'fixture')) WHERE id = ?1", params![id]).unwrap();
        Ok(())
    }).unwrap();
    let complete = format!(
        "mutation {{ completeRoutine(input: {{routineId: \"{id}\"}}) {{ accepted diagnostics }} }}"
    );
    let denied = schema.execute(authenticated(&complete, "bob")).await;
    assert!(!denied.errors.is_empty());
    assert_eq!(
        fixture.row(id).unwrap().status,
        noko_routine::RoutineStatus::Active
    );
    let accepted = success(&schema, authenticated(&complete, "alice")).await;
    assert_eq!(accepted["completeRoutine"]["accepted"], true);
    assert!(
        accepted["completeRoutine"]["diagnostics"]
            .to_string()
            .contains("deactivated")
    );
    assert_eq!(
        fixture
            .store()
            .transaction(|tx| routine::origin(tx, id))
            .unwrap(),
        Some(json!({"source": "fixture"}))
    );
    assert_eq!(
        fixture
            .store()
            .transaction(|tx| routine::owner(tx, id))
            .unwrap()
            .as_deref(),
        Some("alice")
    );
}

#[tokio::test]
async fn routine_access_requires_authenticated_or_locally_trusted_principal() {
    use noko_graphql::registry::RegistryPrincipal;
    use noko_registry::routine::Activator;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct OwnerActivator(Arc<AtomicUsize>);
    impl Activator for OwnerActivator {
        fn deactivate(&self, _: &str) -> Result<(), String> {
            Err("missing request identity".into())
        }
        fn authorize_owned_deactivation(
            &self,
            _: &str,
            principal: &str,
            owner: Option<&str>,
        ) -> Result<(), String> {
            if owner == Some(principal) {
                Ok(())
            } else {
                Err("foreign owner".into())
            }
        }
        fn deactivate_owned(
            &self,
            workflow: &str,
            principal: &str,
            owner: Option<&str>,
        ) -> Result<(), String> {
            self.authorize_owned_deactivation(workflow, principal, owner)?;
            self.0.fetch_add(1, Ordering::SeqCst);
            Ok(())
        }
    }
    let fixture = Fixture::new();
    let deactivations = Arc::new(AtomicUsize::new(0));
    let provider = Arc::new(RoutineProvider::new(
        Arc::new(fixture.store()),
        fixture.root.join("events"),
        fixture.root.to_str().unwrap().into(),
        Some(Arc::new(OwnerActivator(deactivations.clone()))),
        None,
    ));
    let schema = Schema::build(
        RoutineQuery(provider.clone()),
        RoutineMutation(provider),
        EmptySubscription,
    )
    .finish();
    let create = r#"mutation { createRoutine(input: {name: "Owned", task: "Task", every: "1h", workflowName: "flow", deactivateWorkflowOnCompletion: true}) { routine { routineId } } }"#;
    let created = success(&schema, request(create, "", Scope::Operate, false, true)).await;
    let id = created["createRoutine"]["routine"]["routineId"]
        .as_str()
        .unwrap();
    let before = fixture.row(id).unwrap();
    let operations = [
        "{ routines { routines { routineId } } }",
        "query($id: String!) { routine(routineId: $id) { routine { routineId } } }",
        "mutation($id: String!) { setRoutineStatus(input: {routineId: $id, status: DISABLED}) { accepted } }",
        "mutation($id: String!) { setRoutineOverlapPolicy(input: {routineId: $id, overlapPolicy: skip}) { accepted } }",
        "mutation($id: String!) { completeRoutine(input: {routineId: $id}) { accepted } }",
        "mutation($id: String!) { deleteRoutine(input: {routineId: $id}) { accepted } }",
    ];
    for scope in [Scope::Read, Scope::Operate, Scope::Admin] {
        for operation in operations {
            denied(
                &schema,
                request(operation, id, scope, false, false),
                "UNAUTHENTICATED",
            )
            .await;
            assert_eq!(fixture.row(id), Some(before.clone()), "{operation}");
            assert_eq!(deactivations.load(Ordering::SeqCst), 0, "{operation}");
        }
    }
    // Browser sessions use an authenticated console principal even when the
    // routine transport principal's authenticated flag is false.
    let browser = request(operations[1], id, Scope::Read, false, true).data(RoutinePrincipal {
        scope: Scope::Read,
        machine: false,
        authenticated: false,
    });
    success(&schema, browser).await;

    let created_unowned = success(&schema, request(create, "", Scope::Operate, false, true)).await;
    let unowned_id = created_unowned["createRoutine"]["routine"]["routineId"]
        .as_str()
        .unwrap();
    fixture
        .store()
        .immediate_transaction(|tx| {
            tx.connection()
                .execute(
                    "UPDATE routines SET record = json_remove(record, '$.owner') WHERE id = ?1",
                    params![unowned_id],
                )
                .unwrap();
            Ok(())
        })
        .unwrap();
    let trusted = |operation: &str, target: &str| {
        request(operation, target, Scope::Operate, false, false).data(RegistryPrincipal {
            id: "fixture-owner".into(),
            locally_trusted: true,
            authoring: false,
        })
    };
    success(&schema, trusted(operations[0], "")).await;
    for target in [id, unowned_id] {
        success(&schema, trusted(operations[1], target)).await;
        success(&schema, trusted(operations[2], target)).await;
        assert_eq!(
            fixture.row(target).unwrap().status,
            noko_routine::RoutineStatus::Disabled
        );
    }
}
