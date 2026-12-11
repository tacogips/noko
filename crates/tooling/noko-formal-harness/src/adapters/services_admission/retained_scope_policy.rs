use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_graphql::{AllRootScopePolicy, RootKind, Scope};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Services.RetainedScopePolicy",
        function: "supersededRoots",
        kind: AdapterKind::Relational {
            call: inventory,
            relation: absent_from_inventory,
            why: "The model lists retired names; Rust exposes the current inventory, so each retired name must be absent from it.",
        },
    },
    AdapterEntry {
        module: "Services.RetainedScopePolicy",
        function: "retainedRequiredScope",
        kind: AdapterKind::Direct { call: required },
    },
    AdapterEntry {
        module: "Services.RetainedScopePolicy",
        function: "authorizeRetained",
        kind: AdapterKind::Direct { call: authorize },
    },
    AdapterEntry {
        module: "Services.RetainedScopePolicy",
        function: "authorizeRetainedDocument",
        kind: AdapterKind::Direct { call: document },
    },
];

fn root(value: &Value) -> Result<RootKind, AdapterError> {
    match value.get("kind").and_then(Value::as_str) {
        Some("query") => Ok(RootKind::Query),
        Some("mutation") => Ok(RootKind::Mutation),
        _ => Err(AdapterError::Decode("root".into())),
    }
}
fn scope(value: &Value) -> Result<Scope, AdapterError> {
    match value.get("kind").and_then(Value::as_str) {
        Some("read") => Ok(Scope::Read),
        Some("operate") => Ok(Scope::Operate),
        Some("admin") => Ok(Scope::Admin),
        _ => Err(AdapterError::Decode("scope".into())),
    }
}
fn inventory(_: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_graphql::root_fields()
            .iter()
            .map(|f| f.name)
            .collect::<Vec<_>>()
    ))
}
fn absent_from_inventory(_: &Value, actual: &Value, expected: &Value) -> bool {
    match (actual.as_array(), expected.as_array()) {
        (Some(inventory), Some(retired)) => retired.iter().all(|name| !inventory.contains(name)),
        _ => false,
    }
}
fn field(args: &Value) -> Result<&str, AdapterError> {
    args.get("field")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("field".into()))
}
fn required(args: &Value) -> Result<Value, AdapterError> {
    let root = root(&args["root"])?;
    Ok(match noko_graphql::required_scope(root, field(args)?) {
        None => Value::Null,
        Some(scope) => {
            json!({"kind":match scope { Scope::Read => "read", Scope::Operate => "operate", Scope::Admin => "admin" }, "fields":{}})
        }
    })
}
fn authorize(args: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_graphql::authorize_roots(
            [(root(&args["root"])?, field(args)?)],
            scope(&args["scope"])?,
            &AllRootScopePolicy
        )
        .is_ok()
    ))
}
fn document(args: &Value) -> Result<Value, AdapterError> {
    let ops = args
        .get("ops")
        .and_then(Value::as_array)
        .ok_or_else(|| AdapterError::Decode("ops".into()))?;
    let mut fields = Vec::new();
    for op in ops {
        let pair = op
            .as_array()
            .filter(|a| a.len() == 2)
            .ok_or_else(|| AdapterError::Decode("operation".into()))?;
        let kind = root(&pair[0])?;
        for value in pair[1]
            .as_array()
            .ok_or_else(|| AdapterError::Decode("fields".into()))?
        {
            fields.push((
                kind,
                value
                    .as_str()
                    .ok_or_else(|| AdapterError::Decode("field".into()))?,
            ));
        }
    }
    Ok(json!(
        noko_graphql::authorize_roots(fields, scope(&args["scope"])?, &AllRootScopePolicy).is_ok()
    ))
}
