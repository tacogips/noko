mod formal_hooks;
mod runtime;
use formal_hooks::{defaults_budget, input_nodes};
use runtime::{
    active_resolvers, data_presence, ordered_results, runtime_data, runtime_exit, runtime_number,
};

use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_tool_kit::{
    catalog::{Catalog, Operation, OperationKind, TypeRef},
    error::ResourceLimitKind,
    graphql::{
        self,
        ast::{Document, Field, GqlValue},
        projection, validator,
    },
};
use serde_json::{Value, json};
pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "astNodeCount",
        kind: AdapterKind::Direct { call: ast_node },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "astListCount",
        kind: AdapterKind::Direct { call: ast_list },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "astFieldsCount",
        kind: AdapterKind::Direct { call: ast_fields },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "JsonVal.nodeCount",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "checkResultBudget",
        }),
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "jsonListNodes",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "checkResultBudget",
        }),
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "jsonFieldNodes",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "checkResultBudget",
        }),
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "JsonVal.depth",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "checkResultBudget",
        }),
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "jsonListDepth",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "checkResultBudget",
        }),
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "jsonFieldDepth",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "checkResultBudget",
        }),
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "JsonVal.maxWidth",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "checkResultBudget",
        }),
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "jsonListWidth",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "checkResultBudget",
        }),
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "jsonFieldWidth",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "checkResultBudget",
        }),
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "JsonVal.allFinite",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "checkResultBudget",
        }),
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "jsonListFinite",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "checkResultBudget",
        }),
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "jsonFieldFinite",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "checkResultBudget",
        }),
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "inputNodes",
        kind: AdapterKind::Direct { call: input_nodes },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "checkDocumentBudget",
        kind: AdapterKind::KnownDivergence {
            call: document_budget,
            relation: document_budget_class,
            finding: "P9-DIV-AP-A-01: oversized documents report SYNTAX rather than documentBytes; compare only classes because successful node counts are not observable",
            applies: |_| true,
        },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "checkResultBudget",
        kind: AdapterKind::Relational {
            call: result_budget,
            relation: result_budget_class,
            why: "The Rust projection check reports limit errors as one class, while Lean retains the particular limit kind; non-finite JSON cannot be represented by serde_json.",
        },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "validateMutation",
        kind: AdapterKind::Relational {
            call: validate_mutation,
            relation: mutation_class,
            why: "Compare the model boolean with the validator MULTIPLE_MUTATIONS error class for nonempty mutation documents with valid scalar fields.",
        },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "runtimeExitCode",
        kind: AdapterKind::Direct { call: runtime_exit },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "resultData",
        kind: AdapterKind::Relational {
            call: runtime_data,
            relation: data_presence,
            why: "Lean uses a placeholder string for retained data; the runtime returns an object keyed by the selected field.",
        },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "activeQueryResolvers",
        kind: AdapterKind::Relational {
            call: active_resolvers,
            relation: runtime_number,
            why: "An instrumented resolver records maximum simultaneous calls while each resolver yields on the current-thread executor.",
        },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "orderedResults",
        kind: AdapterKind::Relational {
            call: ordered_results,
            relation: runtime_number,
            why: "The runtime returns a keyed object without guaranteed insertion order; compare each requested root value in request order, so response key order itself is not observable.",
        },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "ResourceLimitKind.maxValue",
        kind: AdapterKind::Direct { call: max_value },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "checkMaterializedDefaultsBudget",
        kind: AdapterKind::Direct {
            call: defaults_budget,
        },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "checkDiagnostics",
        kind: AdapterKind::Direct { call: diagnostics },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "malformed",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "classifyEnvelope",
        }),
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "classifyEnvelope",
        kind: AdapterKind::Relational {
            call: classify_envelope,
            relation: envelope_class,
            why: "Compare parser outcome classes for malformed JSON or synthesized valid envelopes matching the modeled observations; raw text in the model is independent of its parsed flags.",
        },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "limitDocumentBytes",
        kind: AdapterKind::Direct {
            call: limit_document_bytes,
        },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "limitTokens",
        kind: AdapterKind::Direct { call: limit_tokens },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "limitDepth",
        kind: AdapterKind::Direct { call: limit_depth },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "limitSelections",
        kind: AdapterKind::Direct {
            call: limit_selections,
        },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "limitRootFields",
        kind: AdapterKind::Direct {
            call: limit_root_fields,
        },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "limitContainerEntries",
        kind: AdapterKind::Direct {
            call: limit_container_entries,
        },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "limitInputValueNodes",
        kind: AdapterKind::Direct {
            call: limit_input_value_nodes,
        },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "limitResolverResultNodes",
        kind: AdapterKind::Direct {
            call: limit_resolver_result_nodes,
        },
    },
    AdapterEntry {
        module: "Protocol.GatewayKitGqlBudget",
        function: "limitConcurrentQueryResolvers",
        kind: AdapterKind::Direct {
            call: limit_concurrent_query_resolvers,
        },
    },
];
fn limit(kind: ResourceLimitKind, constant: usize, args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &[]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    if constant != kind.max_value() {
        return Err(AdapterError::Rust(format!(
            "resource limit mismatch for {kind:?}: constant {constant}, max_value {}",
            kind.max_value()
        )));
    }
    Ok(json!(constant.to_string()))
}
fn limit_document_bytes(args: &Value) -> Result<Value, AdapterError> {
    limit(
        ResourceLimitKind::DocumentBytes,
        graphql::LIMIT_DOCUMENT_BYTES,
        args,
    )
}
fn limit_tokens(args: &Value) -> Result<Value, AdapterError> {
    limit(ResourceLimitKind::Tokens, graphql::LIMIT_TOKENS, args)
}
fn limit_depth(args: &Value) -> Result<Value, AdapterError> {
    limit(ResourceLimitKind::Depth, graphql::LIMIT_DEPTH, args)
}
fn limit_selections(args: &Value) -> Result<Value, AdapterError> {
    limit(
        ResourceLimitKind::Selections,
        graphql::LIMIT_SELECTIONS,
        args,
    )
}
fn limit_root_fields(args: &Value) -> Result<Value, AdapterError> {
    limit(
        ResourceLimitKind::RootFields,
        graphql::LIMIT_ROOT_FIELDS,
        args,
    )
}
fn limit_container_entries(args: &Value) -> Result<Value, AdapterError> {
    limit(
        ResourceLimitKind::ContainerEntries,
        graphql::LIMIT_CONTAINER_ENTRIES,
        args,
    )
}
fn limit_input_value_nodes(args: &Value) -> Result<Value, AdapterError> {
    limit(
        ResourceLimitKind::InputValueNodes,
        graphql::LIMIT_INPUT_VALUE_NODES,
        args,
    )
}
fn limit_resolver_result_nodes(args: &Value) -> Result<Value, AdapterError> {
    limit(
        ResourceLimitKind::ResolverResultNodes,
        graphql::LIMIT_RESOLVER_RESULT_NODES,
        args,
    )
}
fn limit_concurrent_query_resolvers(args: &Value) -> Result<Value, AdapterError> {
    limit(
        ResourceLimitKind::ConcurrentQueryResolvers,
        graphql::LIMIT_CONCURRENT_QUERY_RESOLVERS,
        args,
    )
}
fn max_value(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["x"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let x = &args["x"];
    crate::canon::exact_keys(x, &["kind", "fields"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    crate::canon::exact_keys(&x["fields"], &[]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let kind = match x["kind"].as_str() {
        Some("documentBytes") => ResourceLimitKind::DocumentBytes,
        Some("tokens") => ResourceLimitKind::Tokens,
        Some("depth") => ResourceLimitKind::Depth,
        Some("selections") => ResourceLimitKind::Selections,
        Some("rootFields") => ResourceLimitKind::RootFields,
        Some("containerEntries") => ResourceLimitKind::ContainerEntries,
        Some("inputValueNodes") => ResourceLimitKind::InputValueNodes,
        Some("resolverResultNodes") => ResourceLimitKind::ResolverResultNodes,
        _ => return Err(AdapterError::Decode("unknown resource kind".into())),
    };
    Ok(json!(kind.max_value().to_string()))
}
fn json_value(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["kind", "fields"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let fields = &v["fields"];
    match v["kind"].as_str() {
        Some("null") => {
            crate::canon::exact_keys(fields, &[])
                .map_err(|e| AdapterError::Decode(e.to_string()))?;
            Ok(Value::Null)
        }
        Some("finiteNum") => {
            crate::canon::exact_keys(fields, &[])
                .map_err(|e| AdapterError::Decode(e.to_string()))?;
            Ok(json!(0))
        }
        Some("bool") | Some("str") => {
            crate::canon::exact_keys(fields, &["value"])
                .map_err(|e| AdapterError::Decode(e.to_string()))?;
            let value = &fields["value"];
            if (v["kind"] == "bool" && value.is_boolean())
                || (v["kind"] == "str" && value.is_string())
            {
                Ok(value.clone())
            } else {
                Err(AdapterError::Decode("value".into()))
            }
        }
        Some("arr") => {
            crate::canon::exact_keys(fields, &["xs"])
                .map_err(|e| AdapterError::Decode(e.to_string()))?;
            let xs = fields["xs"]
                .as_array()
                .ok_or_else(|| AdapterError::Decode("xs".into()))?;
            Ok(Value::Array(
                xs.iter().map(json_value).collect::<Result<_, _>>()?,
            ))
        }
        Some("obj") => {
            crate::canon::exact_keys(fields, &["fields"])
                .map_err(|e| AdapterError::Decode(e.to_string()))?;
            let xs = fields["fields"]
                .as_array()
                .ok_or_else(|| AdapterError::Decode("fields".into()))?;
            let mut map = serde_json::Map::new();
            for x in xs {
                crate::canon::exact_keys(x, &["name", "value"])
                    .map_err(|e| AdapterError::Decode(e.to_string()))?;
                let name = x["name"]
                    .as_str()
                    .ok_or_else(|| AdapterError::Decode("name".into()))?;
                if map.insert(name.into(), json_value(&x["value"])?).is_some() {
                    return Err(AdapterError::Domain("duplicate object field".into()));
                }
            }
            Ok(Value::Object(map))
        }
        Some("nonFiniteNum") => Err(AdapterError::Domain(
            "non-finite numbers are not representable in serde_json".into(),
        )),
        _ => Err(AdapterError::Decode("unknown JSON value kind".into())),
    }
}
fn result_budget(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["value"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let value = json_value(&args["value"])?;
    Ok(match projection::check_result(&value) {
        Ok(()) => json!("ok"),
        Err("resolver result exceeds resource limit") => json!("limit"),
        Err(_) => json!("nonFinite"),
    })
}
fn result_budget_class(_args: &Value, actual: &Value, expected: &Value) -> bool {
    let class = match expected["kind"].as_str() {
        Some("ok") => "ok",
        Some("error") if expected["error"]["kind"] == "limit" => "limit",
        Some("error") if expected["error"]["kind"] == "nonFinite" => "nonFinite",
        _ => return false,
    };
    actual == class
}
fn gql_value(value: &Value) -> Result<GqlValue, AdapterError> {
    crate::canon::exact_keys(value, &["kind", "fields"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let f = &value["fields"];
    match value["kind"].as_str() {
        Some("scalar") | Some("variable") => {
            crate::canon::exact_keys(f, &[]).map_err(|e| AdapterError::Decode(e.to_string()))?;
            Ok(if value["kind"] == "scalar" {
                GqlValue::Null
            } else {
                GqlValue::Variable("v".into())
            })
        }
        Some("list") => {
            crate::canon::exact_keys(f, &["xs"])
                .map_err(|e| AdapterError::Decode(e.to_string()))?;
            Ok(GqlValue::List(gql_list(&f["xs"])?))
        }
        Some("object") => {
            crate::canon::exact_keys(f, &["fields"])
                .map_err(|e| AdapterError::Decode(e.to_string()))?;
            Ok(GqlValue::Object(gql_fields(&f["fields"])?))
        }
        _ => Err(AdapterError::Decode("unknown GqlValue".into())),
    }
}
fn gql_list(value: &Value) -> Result<Vec<GqlValue>, AdapterError> {
    value
        .as_array()
        .ok_or_else(|| AdapterError::Decode("xs".into()))?
        .iter()
        .map(gql_value)
        .collect()
}
fn gql_fields(value: &Value) -> Result<Vec<(String, GqlValue)>, AdapterError> {
    value
        .as_array()
        .ok_or_else(|| AdapterError::Decode("fields".into()))?
        .iter()
        .map(|field| {
            crate::canon::exact_keys(field, &["name", "value"])
                .map_err(|e| AdapterError::Decode(e.to_string()))?;
            Ok((
                field["name"]
                    .as_str()
                    .ok_or_else(|| AdapterError::Decode("name".into()))?
                    .into(),
                gql_value(&field["value"])?,
            ))
        })
        .collect()
}
fn ast_node(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["v"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    Ok(json!(gql_value(&args["v"])?.node_count().to_string()))
}
fn ast_list(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["xs"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    Ok(json!(
        gql_list(&args["xs"])?
            .iter()
            .map(GqlValue::node_count)
            .sum::<usize>()
            .to_string()
    ))
}
fn ast_fields(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["fields"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    Ok(json!(
        gql_fields(&args["fields"])?
            .iter()
            .map(|(_, v)| v.node_count())
            .sum::<usize>()
            .to_string()
    ))
}
fn validate_mutation(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["doc"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let doc = &args["doc"];
    crate::canon::exact_keys(
        doc,
        &[
            "isMutation",
            "bytes",
            "tokensWithComments",
            "depth",
            "selections",
            "rootFields",
            "maxContainerEntries",
            "astInputValues",
            "suppliedVarValues",
        ],
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    for key in [
        "bytes",
        "tokensWithComments",
        "depth",
        "selections",
        "maxContainerEntries",
    ] {
        if doc[key] != "0" {
            return Err(AdapterError::Domain(format!("{key} must be zero")));
        }
    }
    for key in ["astInputValues", "suppliedVarValues"] {
        if doc[key].as_array().is_none_or(|v| !v.is_empty()) {
            return Err(AdapterError::Domain(format!("{key} must be empty")));
        }
    }
    let mutation = doc["isMutation"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("isMutation".into()))?;
    let roots = doc["rootFields"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("rootFields".into()))?;
    if roots.len() > 64 || (mutation && roots.is_empty()) {
        return Err(AdapterError::Domain("root count".into()));
    }
    let kind = if mutation {
        OperationKind::Mutation
    } else {
        OperationKind::Query
    };
    let mut fields = Vec::new();
    let mut operations = Vec::new();
    for root in roots {
        crate::canon::exact_keys(root, &["name"])
            .map_err(|e| AdapterError::Decode(e.to_string()))?;
        let name = root["name"]
            .as_str()
            .ok_or_else(|| AdapterError::Decode("name".into()))?
            .to_owned();
        if fields.iter().any(|f: &Field| f.name == name) {
            return Err(AdapterError::Domain("duplicate root".into()));
        }
        fields.push(Field {
            name: name.clone(),
            alias: None,
            arguments: vec![],
            selection: vec![],
        });
        operations.push(Operation {
            name,
            kind,
            description: None,
            args: vec![],
            result_type: Some(TypeRef::Named("String".into())),
        });
    }
    let document = Document {
        kind,
        variables: vec![],
        fields,
    };
    let catalog = Catalog {
        provider: String::new(),
        tier: String::new(),
        operations,
        types: vec![],
    };
    Ok(
        match validator::validate(&document, &serde_json::Map::new(), &catalog) {
            Ok(()) => json!("ok"),
            Err(error) => json!(error.code),
        },
    )
}
fn mutation_class(_args: &Value, actual: &Value, expected: &Value) -> bool {
    match expected.as_bool() {
        Some(true) => actual == "ok",
        Some(false) => actual == "MULTIPLE_MUTATIONS",
        None => false,
    }
}
fn diagnostics(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["d"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let d = &args["d"];
    crate::canon::exact_keys(d, &["httpStatus", "providerErrorCode"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let number = |key: &str| -> Result<Option<u64>, AdapterError> {
        if d[key].is_null() {
            Ok(None)
        } else {
            crate::canon::decode_u64(&d[key])
                .map(Some)
                .map_err(|e| AdapterError::Decode(e.to_string()))
        }
    };
    let status = number("httpStatus")?
        .map(u16::try_from)
        .transpose()
        .map_err(|_| AdapterError::Domain("http status exceeds u16".into()))?;
    let code = number("providerErrorCode")?
        .map(u32::try_from)
        .transpose()
        .map_err(|_| AdapterError::Domain("provider code exceeds u32".into()))?;
    let d = noko_tool_kit::envelope::Diagnostics::new(status, code);
    Ok(
        json!({"httpStatus":d.http_status.map(|n| n.to_string()),"providerErrorCode":d.provider_error_code.map(|n| n.to_string())}),
    )
}
fn document_budget(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["doc"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let d = &args["doc"];
    crate::canon::exact_keys(
        d,
        &[
            "isMutation",
            "bytes",
            "tokensWithComments",
            "depth",
            "selections",
            "rootFields",
            "maxContainerEntries",
            "astInputValues",
            "suppliedVarValues",
        ],
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    if d["isMutation"] != false
        || d["tokensWithComments"] != "0"
        || d["depth"] != "0"
        || d["selections"] != "0"
        || d["maxContainerEntries"] != "0"
        || !(d["rootFields"] == json!([]) || d["rootFields"] == json!([{"name":"field"}]))
    {
        return Err(AdapterError::Domain(
            "only a padded single-field query is supported".into(),
        ));
    }
    let bytes =
        crate::canon::decode_u64(&d["bytes"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    if bytes > 262145 {
        return Err(AdapterError::Domain("document byte count".into()));
    }
    let source = format!(
        "{{field}}{}",
        " ".repeat((bytes as usize).saturating_sub(7))
    );
    let mut document = match noko_tool_kit::graphql::parser::parse(&source) {
        Ok(document) => document,
        Err(e) => return Ok(json!(e.code)),
    };
    let mut variables = serde_json::Map::new();
    for (i, value) in d["suppliedVarValues"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("suppliedVarValues".into()))?
        .iter()
        .enumerate()
    {
        variables.insert(format!("v{i}"), json_value(value)?);
    }
    if !gql_list(&d["astInputValues"])?.is_empty() {
        return Err(AdapterError::Domain(
            "AST input values require real AST arguments".into(),
        ));
    }
    let ty = TypeRef::List(Box::new(TypeRef::List(Box::new(TypeRef::Named(
        "String".into(),
    )))));
    let mut args = Vec::new();
    for name in variables.keys() {
        document.variables.push(graphql::ast::VariableDefinition {
            name: name.clone(),
            ty: ty.clone(),
            default_value: None,
        });
        document.fields[0]
            .arguments
            .push((name.clone(), GqlValue::Variable(name.clone())));
        args.push(noko_tool_kit::catalog::ArgDef {
            name: name.clone(),
            description: None,
            ty: ty.clone(),
            default_value: None,
        });
    }
    #[rustfmt::skip]
    let catalog = Catalog {
        provider: String::new(), tier: String::new(), types: vec![],
        operations: vec![Operation { name: "field".into(), kind: OperationKind::Query,
            description: None, args, result_type: Some(TypeRef::Named("String".into())) }],
    };
    Ok(match validator::validate(&document, &variables, &catalog) {
        Ok(()) => json!("ok"),
        Err(e) if e.limit == Some(ResourceLimitKind::InputValueNodes) => json!("inputValueNodes"),
        Err(e) => json!(e.code),
    })
}
fn document_budget_class(_args: &Value, actual: &Value, expected: &Value) -> bool {
    match expected["kind"].as_str() {
        Some("ok") => actual == "ok",
        Some("error") if expected["error"]["kind"] == "documentBytes" => actual == "SYNTAX",
        Some("error") if expected["error"]["kind"] == "inputValueNodes" => {
            actual == "inputValueNodes"
        }
        _ => false,
    }
}
fn classify_envelope(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["o"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let o = &args["o"];
    crate::canon::exact_keys(
        o,
        &[
            "raw",
            "exitCode",
            "data",
            "requestId",
            "isObject",
            "validJson",
            "ok",
            "invalidOk",
            "hasError",
            "errorIsObject",
            "hasData",
            "errorsPresent",
            "errorsValidArray",
            "parsedErrors",
        ],
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let raw = o["raw"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("raw".into()))?;
    let code = crate::canon::decode_u64(&o["exitCode"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let code = i32::try_from(code).map_err(|_| AdapterError::Domain("exit code".into()))?;
    if !o["data"].is_null()
        || !o["requestId"].is_null()
        || o["invalidOk"] != false
        || o["hasError"] != false
        || o["errorIsObject"] != false
        || o["hasData"] != false
        || o["errorsPresent"] != false
        || o["errorsValidArray"] != false
        || o["parsedErrors"] != json!([])
    {
        return Err(AdapterError::Domain(
            "unsupported envelope observation".into(),
        ));
    }
    let input = if o["validJson"] == false && serde_json::from_str::<Value>(raw).is_err() {
        raw
    } else if o["validJson"] == true && o["isObject"] == true && o["ok"] == true {
        r#"{"ok":true}"#
    } else if o["validJson"] == true && o["isObject"] == true && o["ok"] == false {
        r#"{"ok":false}"#
    } else {
        return Err(AdapterError::Domain(
            "unsupported envelope observation".into(),
        ));
    };
    let result = noko_tool_kit::envelope::parse_cli_output(input, code);
    Ok(
        json!({"rawOutput":result.raw_output,"exitCode":result.exit_code.to_string(),"data":result.data,"requestId":result.request_id,"errors":result.errors.iter().map(|e| &e.message).collect::<Vec<_>>()}),
    )
}
fn envelope_class(args: &Value, actual: &Value, expected: &Value) -> bool {
    ["exitCode", "data", "requestId", "errors"]
        .iter()
        .all(|key| actual[key] == expected[key])
        && (args["o"]["validJson"] == true || actual["rawOutput"] == expected["rawOutput"])
}
