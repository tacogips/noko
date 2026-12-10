//! Registration and result normalization for the reader catalog.
use std::sync::Arc;

use noko_plugin_wrike_core::Executor;
use noko_tool_kit::{
    catalog::OperationKind,
    graphql::runtime::{Resolver, ResolverError, ResolverFuture, ResolverMap},
};
use serde_json::{Map, Value, json};

/// Fail-closed reader errors; upstream details are never exposed by the resolver.
#[derive(Debug, thiserror::Error)]
pub enum ReadError {
    #[error("unknown read operation")]
    UnknownOperation,
    #[error("invalid read arguments")]
    InvalidArguments,
    #[error("invalid read response")]
    InvalidResponse,
    #[error("read operation failed")]
    Execution,
    #[error("{}", noko_plugin_wrike_core::REDACTION_FAILURE_MARKER)]
    Redaction,
    #[error("duplicate read resolver")]
    Duplicate,
}

struct ReadResolver<E> {
    executor: Arc<E>,
    definition: Value,
}

/// Register every catalogued read field with the GraphQL runtime.
///
/// The runtime validates and projects the requested selection set after resolution.
pub fn register_read_resolvers<E>(
    executor: Arc<E>,
    resolvers: &mut ResolverMap,
) -> Result<(), ReadError>
where
    E: Executor + Send + Sync + 'static,
    E::Error: Send + 'static,
{
    let definitions = super::metadata().map_err(|_| ReadError::UnknownOperation)?;
    for definition in &definitions {
        let field = definition["field"]
            .as_str()
            .ok_or(ReadError::UnknownOperation)?;
        let key = (OperationKind::Query, field.to_owned());
        if resolvers.contains_key(&key) {
            return Err(ReadError::Duplicate);
        }
    }
    for definition in definitions {
        let field = definition["field"]
            .as_str()
            .ok_or(ReadError::UnknownOperation)?
            .to_owned();
        resolvers.insert(
            (OperationKind::Query, field),
            Arc::new(ReadResolver {
                executor: Arc::clone(&executor),
                definition,
            }),
        );
    }
    Ok(())
}

impl<E> Resolver for ReadResolver<E>
where
    E: Executor + Send + Sync + 'static,
    E::Error: Send + 'static,
{
    fn resolve(&self, arguments: Map<String, Value>) -> ResolverFuture<'_> {
        let executor = Arc::clone(&self.executor);
        let definition = self.definition.clone();
        Box::pin(async move {
            let result = tokio::task::spawn_blocking(move || {
                validate_arguments(&definition, &arguments)?;
                let mut arguments = arguments;
                if definition["result"]["kind"] == "connection" {
                    let page = arguments.entry("page").or_insert_with(|| json!({}));
                    if page.is_null() {
                        *page = json!({});
                    }
                    let fields = page.as_object_mut().ok_or(ReadError::InvalidArguments)?;
                    if fields.get("pageSize").is_none_or(Value::is_null) {
                        fields.insert("pageSize".into(), json!(100));
                    }
                }
                let id = definition["id"]
                    .as_str()
                    .ok_or(ReadError::UnknownOperation)?;
                let value = executor
                    .execute(id, Value::Object(arguments))
                    .map_err(|error| {
                        if E::is_redaction_failure(&error) {
                            ReadError::Redaction
                        } else {
                            ReadError::Execution
                        }
                    })?;
                normalize(&definition, value)
            })
            .await
            .map_err(|_| ReadError::Execution)
            .and_then(|value| value);
            result.map_err(|error| ResolverError {
                message: error.to_string(),
                published: true,
            })
        })
    }
}

pub(crate) fn validate_arguments(
    definition: &Value,
    args: &Map<String, Value>,
) -> Result<(), ReadError> {
    let fields = definition["arguments"]
        .as_array()
        .ok_or(ReadError::UnknownOperation)?;
    if args
        .keys()
        .any(|key| !fields.iter().any(|field| field["name"] == *key))
    {
        return Err(ReadError::InvalidArguments);
    }
    for field in fields {
        let name = field["name"].as_str().ok_or(ReadError::UnknownOperation)?;
        let value = args.get(name).filter(|value| !value.is_null());
        if field["required"] == true && value.is_none() {
            return Err(ReadError::InvalidArguments);
        }
        if let Some(value) = value {
            if let (Some(limit), Some(items)) = (field["maximumCount"].as_u64(), value.as_array())
                && items.len() as u64 > limit
            {
                return Err(ReadError::InvalidArguments);
            }
            if name == "page" {
                let page = value.as_object().ok_or(ReadError::InvalidArguments)?;
                if page
                    .keys()
                    .any(|key| key != "pageSize" && key != "nextPageToken")
                {
                    return Err(ReadError::InvalidArguments);
                }
                if let Some(size) = page.get("pageSize").filter(|value| !value.is_null()) {
                    let size = size.as_u64().ok_or(ReadError::InvalidArguments)?;
                    let maximum = definition["maximumPageSize"].as_u64().unwrap_or(1000);
                    if size == 0 || size > maximum {
                        return Err(ReadError::InvalidArguments);
                    }
                }
            }
        }
    }
    Ok(())
}

fn normalize(definition: &Value, response: Value) -> Result<Value, ReadError> {
    let kind = definition["result"]["kind"]
        .as_str()
        .ok_or(ReadError::UnknownOperation)?;
    let shape = &definition["result"]["shape"];
    let data = response.get("data").cloned().unwrap_or(response.clone());
    match kind {
        "list" | "connection" => {
            let items = data.as_array().ok_or(ReadError::InvalidResponse)?;
            let nodes = items
                .iter()
                .map(|item| shape_object(shape, item))
                .collect::<Result<Vec<_>, _>>()?;
            if kind == "list" {
                Ok(Value::Array(nodes))
            } else {
                Ok(
                    json!({"pageInfo": {"resultCount": nodes.len(), "nextPageToken": response.get("nextPageToken").cloned().unwrap_or(Value::Null)}, "nodes": nodes}),
                )
            }
        }
        "single" | "fileOutput" => {
            let item = if let Some(items) = data.as_array() {
                if items.len() > 1 {
                    return Err(ReadError::InvalidResponse);
                }
                items.first().cloned().unwrap_or(Value::Null)
            } else {
                data
            };
            if item.is_null() && kind == "single" {
                Ok(Value::Null)
            } else {
                shape_object(shape, &item)
            }
        }
        _ => Err(ReadError::UnknownOperation),
    }
}

fn shape_object(shape: &Value, item: &Value) -> Result<Value, ReadError> {
    let source = item.as_object().ok_or(ReadError::InvalidResponse)?;
    let fields = shape["fields"]
        .as_array()
        .ok_or(ReadError::UnknownOperation)?;
    let mut output = Map::new();
    for field in fields {
        let name = field["name"].as_str().ok_or(ReadError::UnknownOperation)?;
        let upstream = field["upstreamName"]
            .as_str()
            .ok_or(ReadError::UnknownOperation)?;
        let value = source.get(upstream).cloned().unwrap_or(Value::Null);
        if value.is_null() && field["required"] == true {
            return Err(ReadError::InvalidResponse);
        }
        let value = match field["type"]["kind"].as_str() {
            Some("object") if !value.is_null() => shape_object(&field["type"]["shape"], &value)?,
            Some("objectList") if !value.is_null() => Value::Array(
                value
                    .as_array()
                    .ok_or(ReadError::InvalidResponse)?
                    .iter()
                    .map(|v| shape_object(&field["type"]["shape"], v))
                    .collect::<Result<Vec<_>, _>>()?,
            ),
            Some("identifier" | "string" | "date" | "dateTime")
                if value.is_null() || value.is_string() =>
            {
                value
            }
            Some("boolean") if value.is_null() || value.is_boolean() => value,
            Some("integer") if value.is_null() || value.is_i64() || value.is_u64() => value,
            Some("number") if value.is_null() || value.is_number() => value,
            Some("identifierList" | "stringList")
                if value.is_null()
                    || value
                        .as_array()
                        .is_some_and(|items| items.iter().all(Value::is_string)) =>
            {
                value
            }
            Some("object" | "objectList") if value.is_null() => value,
            Some(_) => return Err(ReadError::InvalidResponse),
            None => return Err(ReadError::UnknownOperation),
        };
        output.insert(name.to_owned(), value);
    }
    Ok(Value::Object(output))
}

#[cfg(test)]
mod tests {
    use super::shape_object;
    use serde_json::json;

    #[test]
    fn shape_uses_upstream_name_for_renamed_field() {
        let shape = json!({"fields":[{"name":"displayName","upstreamName":"name","required":true,"type":{"kind":"string"}}]});
        assert_eq!(
            shape_object(&shape, &json!({"name":"fixture"})).unwrap(),
            json!({"displayName":"fixture"})
        );
    }
}
