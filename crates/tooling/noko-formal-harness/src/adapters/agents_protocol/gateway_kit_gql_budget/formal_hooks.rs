use super::{AdapterError, Catalog, TypeRef, Value, gql_list, json, json_value};
use noko_tool_kit::catalog::{ArgDef, NamedType, NamedTypeKind};

pub(super) fn input_nodes(args: &Value) -> Result<Value, AdapterError> {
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
    let mut total = gql_list(&doc["astInputValues"])?
        .iter()
        .map(|v| v.node_count())
        .sum();
    for value in doc["suppliedVarValues"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("suppliedVarValues".into()))?
    {
        noko_tool_kit::formal_hooks::json_nodes(&json_value(value)?, &mut total)
            .map_err(|_| AdapterError::Domain("input exceeds production limits".into()))?;
    }
    Ok(json!(total.to_string()))
}

pub(super) fn defaults_budget(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["n", "defaults"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let n =
        crate::canon::decode_u64(&args["n"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let defaults = crate::canon::decode_u64(&args["defaults"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    if n > 10_000 || defaults > 10_001 {
        return Err(AdapterError::Domain(
            "budget outside bounded fixture".into(),
        ));
    }
    let fields = (0..defaults)
        .map(|i| ArgDef {
            name: format!("field{i}"),
            description: None,
            ty: TypeRef::Named("String".into()),
            default_value: Some(Value::Null),
        })
        .collect();
    let catalog = Catalog {
        provider: String::new(),
        tier: String::new(),
        operations: vec![],
        types: vec![NamedType {
            name: "Input".into(),
            description: None,
            kind: NamedTypeKind::InputObject {
                input_fields: fields,
            },
        }],
    };
    let mut total = n as usize;
    let value = json!({});
    let result = noko_tool_kit::formal_hooks::default_nodes(
        Some(&value),
        &TypeRef::Named("Input".into()),
        &catalog,
        &mut total,
        1,
    );
    Ok(match result {
        Ok(()) => json!({"kind":"ok", "value":total.to_string()}),
        Err(_) => json!({"kind":"error", "error":{"kind":"inputValueNodes", "fields":{}}}),
    })
}
