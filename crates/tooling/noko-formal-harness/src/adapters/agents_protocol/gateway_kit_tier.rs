use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_plugin_ganalytics_core::tiers::{self, Tier};
use noko_tool_kit::{
    Catalog, Operation, OperationKind, TypeRef,
    graphql::{Resolver, ResolverFuture, ResolverMap, Runtime},
};
use serde_json::{Value, json};
use std::sync::Arc;

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Protocol.GatewayKitTier",
        function: "tierForbidden",
        kind: AdapterKind::Relational {
            call: tier_forbidden,
            relation: tier_tables,
            why: "The model names forbidden privilege levels; the analytics tables classify individual operations at those levels.",
        },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitTier",
        function: "printedSchema",
        kind: AdapterKind::Relational {
            call: printed_schema,
            relation: schema_operations,
            why: "SDL groups operation fields by kind while the model returns catalog keys in input order.",
        },
    },
];

fn tier_forbidden(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["x"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    crate::canon::exact_keys(&args["x"], &["kind", "fields"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    crate::canon::exact_keys(&args["x"]["fields"], &[])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let tier = match args.pointer("/x/kind").and_then(Value::as_str) {
        Some("reader") => Tier::Reader,
        Some("writer") => Tier::Writer,
        Some("admin") => Tier::Admin,
        _ => return Err(AdapterError::Decode("tier".into())),
    };
    let writer: Vec<bool> = tiers::WRITER_MUTATIONS
        .iter()
        .map(|name| tiers::known_tier(name, true).is_some_and(|required| required > tier))
        .collect();
    let admin: Vec<bool> = tiers::ADMIN_MUTATIONS
        .iter()
        .map(|name| tiers::known_tier(name, true).is_some_and(|required| required > tier))
        .chain(
            tiers::ADMIN_QUERIES
                .iter()
                .map(|name| tiers::known_tier(name, false).is_some_and(|required| required > tier)),
        )
        .collect();
    Ok(json!({"write": writer, "admin": admin}))
}
fn tier_tables(_: &Value, actual: &Value, expected: &Value) -> bool {
    let Some(forbidden) = expected.as_array() else {
        return false;
    };
    if forbidden
        .iter()
        .any(|item| !matches!(item.as_str(), Some("write" | "admin")))
        || forbidden.len() > 2
        || (forbidden.len() == 2 && forbidden[0] == forbidden[1])
    {
        return false;
    }
    ["write", "admin"].iter().all(|level| {
        let Some(values) = actual.get(level).and_then(Value::as_array) else {
            return false;
        };
        !values.is_empty()
            && values.iter().all(|v| {
                v.as_bool() == Some(forbidden.iter().any(|item| item.as_str() == Some(level)))
            })
    })
}

struct Dummy;
impl Resolver for Dummy {
    fn resolve(&self, _: serde_json::Map<String, Value>) -> ResolverFuture<'_> {
        Box::pin(async { Ok(Value::Null) })
    }
}
fn catalog(value: &Value) -> Result<Catalog, AdapterError> {
    crate::canon::exact_keys(value, &["operations", "isReadOnly"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let operations = value
        .get("operations")
        .and_then(Value::as_array)
        .ok_or_else(|| AdapterError::Decode("operations".into()))?
        .iter()
        .map(|op| {
            let pair = op
                .as_array()
                .filter(|p| p.len() == 2)
                .ok_or_else(|| AdapterError::Decode("operation pair".into()))?;
            crate::canon::exact_keys(&pair[0], &["kind", "fields"])
                .map_err(|e| AdapterError::Decode(e.to_string()))?;
            crate::canon::exact_keys(&pair[0]["fields"], &[])
                .map_err(|e| AdapterError::Decode(e.to_string()))?;
            let kind = match pair[0].get("kind").and_then(Value::as_str) {
                Some("query") => OperationKind::Query,
                Some("mutation") => OperationKind::Mutation,
                Some("command") => OperationKind::Command,
                _ => return Err(AdapterError::Decode("operation kind".into())),
            };
            let name = pair[1]
                .as_str()
                .ok_or_else(|| AdapterError::Decode("operation name".into()))?;
            if name.is_empty()
                || !name.bytes().enumerate().all(|(i, c)| {
                    c == b'_' || c.is_ascii_alphabetic() || i > 0 && c.is_ascii_digit()
                })
            {
                return Err(AdapterError::Domain("GraphQL identifier".into()));
            }
            Ok(Operation {
                name: name.into(),
                kind,
                description: None,
                args: vec![],
                result_type: Some(TypeRef::Named("String".into())),
            })
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(Catalog {
        provider: "formal".into(),
        tier: "formal".into(),
        operations,
        types: vec![],
    })
}
fn printed_schema(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["cfg"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let cfg = args
        .get("cfg")
        .ok_or_else(|| AdapterError::Decode("cfg".into()))?;
    crate::canon::exact_keys(cfg, &["fullCatalog", "authorizedCatalog", "resolvers"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let full = catalog(
        cfg.get("fullCatalog")
            .ok_or_else(|| AdapterError::Decode("fullCatalog".into()))?,
    )?;
    let authorized = catalog(
        cfg.get("authorizedCatalog")
            .ok_or_else(|| AdapterError::Decode("authorizedCatalog".into()))?,
    )?;
    let mut resolvers = ResolverMap::new();
    for op in &authorized.operations {
        resolvers.insert((op.kind, op.name.clone()), Arc::new(Dummy));
    }
    let runtime =
        Runtime::new(full, authorized, resolvers).map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(json!(runtime.printed_schema()))
}
fn schema_operations(_: &Value, actual: &Value, expected: &Value) -> bool {
    let (Some(sdl), Some(expected)) = (actual.as_str(), expected.as_array()) else {
        return false;
    };
    let mut normalized = String::new();
    for (kind, name) in [
        ("query", "Query"),
        ("mutation", "Mutation"),
        ("command", "Command"),
    ] {
        let mut fields = String::new();
        for operation in expected {
            let Some(pair) = operation.as_array().filter(|pair| pair.len() == 2) else {
                return false;
            };
            let Some(operation_kind) = pair[0].get("kind").and_then(Value::as_str) else {
                return false;
            };
            let Some(field) = pair[1].as_str() else {
                return false;
            };
            if !["query", "mutation", "command"].contains(&operation_kind) {
                return false;
            }
            if operation_kind == kind {
                fields.push_str(&format!("  {field}: String\n"));
            }
        }
        if !fields.is_empty() {
            normalized.push_str(&format!("type {name} {{\n{fields}}}\n\n"));
        }
    }
    sdl == normalized
}
