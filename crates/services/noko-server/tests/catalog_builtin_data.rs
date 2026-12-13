#![cfg(unix)]
#[path = "support/catalog_fixture.rs"]
mod catalog_fixture;
#[path = "catalog_builtin_data/data.rs"]
mod data;
#[path = "catalog_builtin_data/kv.rs"]
mod kv;

use catalog_fixture::CatalogFixture;
use noko_sqlitex::turso::params;
use serde_json::{Value, json};

fn workflow(f: &CatalogFixture, name: &str, id: &str, config: Value) {
    f.write_workflow(name, json!({"id":name,"nodes":[{"id":"n","kind":"plugin","pluginId":id,"version":"1","config":config}],"steps":[{"id":"n","nodeId":"n"}]}));
}

fn row_counts(f: &CatalogFixture) -> (i64, i64) {
    f.store
        .transaction(|tx| {
            let conn = tx.connection();
            Ok((
                conn.query_row("SELECT count(*) FROM workflow_runtime_snapshots", [], |r| {
                    r.get(0)
                })
                .unwrap(),
                conn.query_row(
                    "SELECT count(*) FROM workflow_runtime_executions",
                    [],
                    |r| r.get(0),
                )
                .unwrap(),
            ))
        })
        .unwrap()
}

fn failure_count(f: &CatalogFixture, message: &str) -> i64 {
    f.store.transaction(|tx| {
        Ok(tx.connection().query_row(
            "SELECT count(*) FROM workflow_runtime_payloads WHERE instr(CAST(payload AS TEXT), ?1) > 0",
            params![message], |r| r.get(0),
        ).unwrap())
    }).unwrap()
}

async fn run(f: &mut CatalogFixture, name: &str, id: &str, config: Value, input: Value) -> Value {
    workflow(f, name, id, config);
    let result = f.launch(name, [("n".into(), input)].into()).await.unwrap();
    assert_eq!(result.status, "completed");
    let outputs = f.outputs("n");
    assert_eq!(outputs.len(), 1);
    outputs[0].clone()
}
#[path = "catalog_builtin_data/manifest_intent.rs"]
// Record-manifest is stateless; the architect waives durable-ID requirements (3) and (4).
mod manifest_intent;
