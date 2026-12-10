use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_plugin_apple_core::AppleRole;
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Apple.GqlSchema",
        function: "nestedVariableValidation",
        kind: AdapterKind::Direct {
            call: nested_variable_validation,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.GqlSchema",
        function: "validSchemaType",
        kind: AdapterKind::Direct {
            call: valid_schema_type,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.GqlSchema",
        function: "catalogNames",
        kind: AdapterKind::Direct {
            call: catalog_names,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.GqlSchema",
        function: "coerceFloatInt",
        kind: AdapterKind::Direct {
            call: coerce_float_int,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.GqlSchema",
        function: "searchSchemaNames",
        kind: AdapterKind::Direct {
            call: search_schema_names,
        },
    },
];

struct InputSchema;

impl noko_plugin_apple_gql::SchemaView for InputSchema {
    fn root_field(
        &self,
        _: noko_plugin_apple_gql::OperationKind,
        name: &str,
    ) -> Option<noko_plugin_apple_gql::FieldShape> {
        (name == "probe").then(|| noko_plugin_apple_gql::FieldShape {
            arguments: std::collections::BTreeMap::from([(
                "input".into(),
                noko_plugin_apple_gql::TypeRef::Named("SampleInput".into()),
            )]),
            ..Default::default()
        })
    }

    fn named_input_type(&self, name: &str) -> Option<noko_plugin_apple_gql::NamedInputType> {
        use noko_plugin_apple_gql::{NamedInputType, TypeRef};
        match name {
            "Color" => Some(NamedInputType::Enum(vec!["RED".into(), "GREEN".into()])),
            "SampleInput" => Some(NamedInputType::InputObject(
                std::collections::BTreeMap::from([
                    (
                        "name".into(),
                        TypeRef::NonNull(Box::new(TypeRef::Named("String".into()))),
                    ),
                    ("count".into(), TypeRef::Named("Int".into())),
                ]),
            )),
            _ => None,
        }
    }
}

fn nested_variable_validation(input: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(input, &["nested", "name"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let nested = input["nested"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("nested".into()))?;
    let name = input["name"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("name".into()))?;
    if name.is_empty() || !name.bytes().all(|byte| byte.is_ascii_lowercase()) {
        return Err(AdapterError::Domain(
            "name must be nonempty lowercase ASCII".into(),
        ));
    }
    let source = if nested {
        format!("query {{ probe(input: {{name: [${name}]}}) }}")
    } else {
        format!("query {{ probe(input: {{name: [\"{name}\"]}}) }}")
    };
    let document = noko_plugin_apple_gql::parse_document(
        &source,
        &noko_plugin_apple_gql::GqlLimits::default(),
    )
    .map_err(|error| AdapterError::Rust(format!("{error:?}")))?;
    Ok(json!(
        noko_plugin_apple_gql::validate(AppleRole::Full, &document, &InputSchema).is_ok()
    ))
}

fn valid_schema_type(input: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_apple_gql::TypeRef;
    crate::canon::exact_keys(input, &["type", "value"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let name = input["type"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("type".into()))?;
    let ty = match name {
        "IntList" => TypeRef::List(Box::new(TypeRef::Named("Int".into()))),
        "Int" | "Float" | "String" | "Boolean" | "ID" | "SampleInput" | "Color" => {
            TypeRef::Named(name.into())
        }
        _ => return Err(AdapterError::Domain("unsupported schema type".into())),
    };
    let tagged_float = input["value"]
        .as_object()
        .and_then(|object| (object.len() == 1).then(|| object.get("$float")).flatten());
    let decoded_value = if let Some(value) = tagged_float {
        let decimal = value
            .as_str()
            .ok_or_else(|| AdapterError::Decode("float tag must be a string".into()))?;
        let parsed: Value = serde_json::from_str(decimal)
            .map_err(|error| AdapterError::Decode(error.to_string()))?;
        if !parsed.as_number().is_some_and(serde_json::Number::is_f64) {
            return Err(AdapterError::Decode("float tag must denote a float".into()));
        }
        parsed
    } else {
        input["value"].clone()
    };
    Ok(json!(
        noko_plugin_apple_gql::formal_hooks::valid_schema_type(
            &decoded_value,
            &ty,
            &InputSchema,
            0
        )
    ))
}

fn search_schema_names(input: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(input, &["role", "query"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let role = match input["role"].as_str() {
        Some("reader") => AppleRole::Reader,
        Some("full" | "helper") => AppleRole::Full,
        _ => return Err(AdapterError::Domain("role".into())),
    };
    let query = input["query"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("query".into()))?;
    Ok(json!(
        noko_plugin_apple_schema::search_schema(role, query)
            .into_iter()
            .map(|entry| entry.name)
            .collect::<Vec<_>>()
    ))
}

fn catalog_names(input: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(input, &["role"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let role = match input["role"].as_str() {
        Some("reader") => AppleRole::Reader,
        Some("full" | "helper") => AppleRole::Full,
        _ => return Err(AdapterError::Domain("role".into())),
    };
    let mut catalog = noko_plugin_apple_schema::formal_hooks::catalog();
    if role == AppleRole::Reader {
        catalog.retain(|entry| entry.kind == noko_plugin_apple_gql::OperationKind::Query);
    }
    catalog.sort_by(|a, b| a.name.cmp(&b.name));
    let names: Vec<_> = catalog.into_iter().map(|entry| entry.name).collect();
    let schema_names: Vec<_> = noko_plugin_apple_schema::AppleSchema::for_role(role)
        .entries()
        .iter()
        .map(|entry| entry.name.clone())
        .collect();
    if names != schema_names {
        return Err(AdapterError::Rust("catalog and role schema differ".into()));
    }
    Ok(json!(names))
}

fn coerce_float_int(input: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(input, &["value"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let value = crate::canon::decode_i64(&input["value"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let defs = [noko_plugin_apple_gql::VariableDefinition {
        name: "x".into(),
        ty: noko_plugin_apple_gql::TypeRef::Named("Float".into()),
        default_value: None,
    }];
    let values = serde_json::Map::from_iter([("x".into(), json!(value))]);
    Ok(json!(
        noko_plugin_apple_gql::coerce_variables(&defs, &values).is_ok()
    ))
}
