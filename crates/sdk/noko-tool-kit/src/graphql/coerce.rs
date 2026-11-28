//! Conversion of literal input values and supplied variables.

use super::{GraphqlError, ast::GqlValue};
use serde_json::{Map, Value};

pub fn value_to_json(
    value: &GqlValue,
    variables: &Map<String, Value>,
) -> Result<Value, GraphqlError> {
    match value {
        GqlValue::Null => Ok(Value::Null),
        GqlValue::Boolean(value) => Ok(Value::Bool(*value)),
        GqlValue::Number(value) => Ok(Value::Number(value.clone())),
        GqlValue::String(value) | GqlValue::Enum(value) => Ok(Value::String(value.clone())),
        GqlValue::Variable(name) => variables.get(name).cloned().ok_or_else(|| {
            GraphqlError::new("MISSING_VARIABLE", format!("missing variable '{name}'"))
        }),
        GqlValue::List(values) => values
            .iter()
            .map(|value| {
                if matches!(value, GqlValue::Variable(name) if !variables.contains_key(name)) {
                    Ok(Value::Null)
                } else {
                    value_to_json(value, variables)
                }
            })
            .collect::<Result<Vec<_>, _>>()
            .map(Value::Array),
        GqlValue::Object(fields) => {
            let mut result = Map::new();
            for (name, value) in fields {
                if matches!(value, GqlValue::Variable(name) if !variables.contains_key(name)) {
                    continue;
                }
                result.insert(name.clone(), value_to_json(value, variables)?);
            }
            Ok(Value::Object(result))
        }
    }
}

/// Applies catalog input defaults and list coercion to a validated value.
pub fn materialize(
    value: Value,
    ty: &crate::catalog::TypeRef,
    catalog: &crate::catalog::Catalog,
) -> Result<Value, GraphqlError> {
    fn recurse(
        value: Value,
        ty: &crate::catalog::TypeRef,
        catalog: &crate::catalog::Catalog,
        depth: usize,
    ) -> Result<Value, GraphqlError> {
        use crate::catalog::{NamedTypeKind, TypeRef};
        use crate::error::ResourceLimitKind;
        if depth > super::LIMIT_DEPTH {
            return Err(GraphqlError::resource(ResourceLimitKind::Depth));
        }
        if value.is_null() {
            return Ok(value);
        }
        match ty {
            TypeRef::NonNull(inner) => recurse(value, inner, catalog, depth),
            TypeRef::List(inner) => {
                let values = match value {
                    Value::Array(values) => values,
                    other => vec![other],
                };
                values
                    .into_iter()
                    .map(|value| recurse(value, inner, catalog, depth + 1))
                    .collect::<Result<Vec<_>, _>>()
                    .map(Value::Array)
            }
            TypeRef::Named(name) => {
                let Some(typ) = catalog.named_type(name) else {
                    return Ok(value);
                };
                let NamedTypeKind::InputObject { input_fields } = &typ.kind else {
                    return Ok(value);
                };
                let Value::Object(mut fields) = value else {
                    return Ok(value);
                };
                let mut seen = std::collections::BTreeSet::new();
                for field in input_fields {
                    if !seen.insert(&field.name) {
                        continue;
                    }
                    let current = fields
                        .remove(&field.name)
                        .or_else(|| field.default_value.clone());
                    if let Some(current) = current {
                        fields.insert(
                            field.name.clone(),
                            recurse(current, &field.ty, catalog, depth + 1)?,
                        );
                    }
                }
                Ok(Value::Object(fields))
            }
        }
    }
    recurse(value, ty, catalog, 1)
}
