use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_graphql::{AllRootScopePolicy, RootKind, Scope, ScopePolicy, authorize_roots};
use serde_json::{Value, json};
pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Services.PluginGraphqlAdmission",
        function: "requiredScope",
        kind: AdapterKind::Relational {
            call: required_scope,
            relation: scope_name,
            why: "The public GraphQL inventory uses Read and Operate for plugin roots; other roots may have generic scopes, so require generic authorization to agree with their classification while the plugin model returns null.",
        },
    },
    AdapterEntry {
        module: "Services.PluginGraphqlAdmission",
        function: "authorizeField",
        kind: AdapterKind::Direct {
            call: authorize_field,
        },
    },
    AdapterEntry {
        module: "Services.PluginGraphqlAdmission",
        function: "authorizeDocument",
        kind: AdapterKind::Relational {
            call: authorize_document,
            relation: same_bool,
            why: "Replay each operation through the production GraphQL traversal. Empty operation lists are vacuously accepted by the model; GraphQL syntax does not admit an empty operation.",
        },
    },
];
fn required_scope(args: &Value) -> Result<Value, AdapterError> {
    let field = &args["field"];
    let name = field["name"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("field name".into()))?;
    let root = match field["kind"]["kind"].as_str() {
        Some("query") => RootKind::Query,
        Some("mutation") => RootKind::Mutation,
        _ => return Err(AdapterError::Domain("query or mutation required".into())),
    };
    let policy = AllRootScopePolicy;
    let scope = policy.required_scope(root, name);
    let granted = scope.unwrap_or(Scope::Admin);
    let allowed = authorize_roots([(root, name)], granted, &policy).is_ok();
    Ok(
        json!({"scope":match scope { Some(Scope::Read) => Some("read"), Some(Scope::Operate) => Some("operate"), Some(Scope::Admin) => Some("admin"), None => None }, "allowed":allowed}),
    )
}
fn scope_name(args: &Value, rust: &Value, oracle: &Value) -> bool {
    let name = args["field"]["name"].as_str();
    if !matches!(name, Some("plugin" | "runPluginAction")) {
        let scope = rust["scope"].as_str();
        return oracle.is_null()
            && matches!(scope, None | Some("read" | "operate" | "admin"))
            && rust["allowed"].as_bool() == Some(scope.is_some());
    }
    let mapped = match oracle.as_str() {
        Some("plugin:read") => Some("read"),
        Some("plugin:run") => Some("operate"),
        None if oracle.is_null() => None,
        _ => return false,
    };
    rust["scope"].as_str() == mapped && rust["allowed"].as_bool() == Some(mapped.is_some())
}

fn authorize_field(args: &Value) -> Result<Value, AdapterError> {
    let operation = vec![args["field"].clone()];
    Ok(json!(authorize_operation(&args["invocation"], &operation)?))
}
fn authorize_document(args: &Value) -> Result<Value, AdapterError> {
    let operations = args["operations"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("operations".into()))?;
    for operation in operations {
        let fields = operation
            .as_array()
            .ok_or_else(|| AdapterError::Decode("operation".into()))?;
        if !authorize_operation(&args["invocation"], fields)? {
            return Ok(json!(false));
        }
    }
    Ok(json!(true))
}
fn same_bool(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}
fn authorize_operation(ctx: &Value, fields: &[Value]) -> Result<bool, AdapterError> {
    if fields.is_empty() {
        return Ok(true);
    }
    let mut fixture_ctx = ctx.clone();
    fixture_ctx["pluginId"] = json!("example");
    for field in fields {
        let kind = field["kind"]["kind"]
            .as_str()
            .ok_or_else(|| AdapterError::Decode("kind".into()))?;
        let name = field["name"]
            .as_str()
            .ok_or_else(|| AdapterError::Decode("name".into()))?;
        if !name
            .chars()
            .enumerate()
            .all(|(i, c)| c == '_' || c.is_ascii_alphabetic() || (i > 0 && c.is_ascii_digit()))
            || name.is_empty()
        {
            return Err(AdapterError::Domain("invalid GraphQL identifier".into()));
        }
        let target = if field["target"].is_null() {
            String::new()
        } else {
            format!(
                "(id:{})",
                serde_json::to_string(
                    field["target"]
                        .as_str()
                        .ok_or_else(|| AdapterError::Decode("target".into()))?
                )
                .map_err(|e| AdapterError::Decode(e.to_string()))?
            )
        };
        let query = format!("{kind} {{ {name}{target} }}");
        let document = async_graphql_parser::parse_query(&query)
            .map_err(|e| AdapterError::Domain(e.to_string()))?;
        let err = std::cell::RefCell::new(None);
        let result = noko_graphql::formal_hooks::authorize_plugin_document(
            &document,
            &async_graphql::Variables::default(),
            |scope, id| {
                let mapped_id = if Some(id) == ctx["pluginId"].as_str() {
                    "example"
                } else {
                    "other"
                };
                let input = json!({"ctx":fixture_ctx,"op":{"kind":"scoped","fields":{"reqScope":scope,"targetPlugin":mapped_id}}});
                match super::plugin_system::authorize_host_call(&input) {
                    Ok(Value::Bool(true)) => Ok(()),
                    Ok(_) => Err(noko_graphql::GraphqlError::ScopeInsufficient),
                    Err(e) => {
                        *err.borrow_mut() = Some(e);
                        Err(noko_graphql::GraphqlError::ScopeInsufficient)
                    }
                }
            },
        );
        if let Some(e) = err.into_inner() {
            return Err(e);
        }
        if result.is_err() {
            return Ok(false);
        }
    }
    Ok(true)
}
