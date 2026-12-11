use noko_plugin_wrike_core::Executor;
use noko_tool_kit::{
    catalog::OperationKind,
    graphql::runtime::{Resolver, ResolverError, ResolverFuture, ResolverMap},
};
use serde_json::{Map, Value};
use std::sync::Arc;

#[derive(Debug, thiserror::Error)]
pub enum MutationError {
    #[error("invalid mutation definition")]
    InvalidDefinition,
    #[error("invalid mutation arguments")]
    InvalidArguments,
    #[error("invalid mutation response")]
    InvalidResponse,
    #[error("mutation execution failed")]
    Execution,
    #[error("{}", noko_plugin_wrike_core::REDACTION_FAILURE_MARKER)]
    Redaction,
    #[error("duplicate mutation resolver")]
    Duplicate,
}

struct MutationResolver<E> {
    executor: Arc<E>,
    definition: Value,
}

fn register<E: Executor + Send + Sync + 'static>(
    executor: Arc<E>,
    resolvers: &mut ResolverMap,
) -> Result<(), MutationError>
where
    E::Error: Send + 'static,
{
    let definitions = super::metadata().map_err(|_| MutationError::InvalidDefinition)?;
    for definition in &definitions {
        let field = definition["field"]
            .as_str()
            .ok_or(MutationError::InvalidDefinition)?;
        if resolvers.contains_key(&(OperationKind::Mutation, field.to_owned())) {
            return Err(MutationError::Duplicate);
        }
    }
    for definition in definitions {
        let field = definition["field"]
            .as_str()
            .ok_or(MutationError::InvalidDefinition)?
            .to_owned();
        resolvers.insert(
            (OperationKind::Mutation, field),
            Arc::new(MutationResolver {
                executor: Arc::clone(&executor),
                definition,
            }),
        );
    }
    Ok(())
}

impl<E: Executor + Send + Sync + 'static> Resolver for MutationResolver<E>
where
    E::Error: Send + 'static,
{
    fn resolve(&self, arguments: Map<String, Value>) -> ResolverFuture<'_> {
        let executor = Arc::clone(&self.executor);
        let definition = self.definition.clone();
        Box::pin(async move {
            let result = tokio::task::spawn_blocking(move || {
                validate_fields(
                    definition["arguments"]
                        .as_array()
                        .ok_or(MutationError::InvalidDefinition)?,
                    &Value::Object(arguments.clone()),
                )?;
                execute(&*executor, &definition, Value::Object(arguments))
            })
            .await
            .map_err(|_| MutationError::Execution)
            .and_then(|v| v);
            result.map_err(|error| ResolverError {
                message: error.to_string(),
                published: true,
            })
        })
    }
}

pub(crate) fn validate_fields(fields: &[Value], value: &Value) -> Result<(), MutationError> {
    let object = value.as_object().ok_or(MutationError::InvalidArguments)?;
    if object
        .keys()
        .any(|key| !fields.iter().any(|field| field["name"] == *key))
    {
        return Err(MutationError::InvalidArguments);
    }
    for field in fields {
        let name = field["name"]
            .as_str()
            .ok_or(MutationError::InvalidDefinition)?;
        let Some(value) = object.get(name).filter(|v| !v.is_null()) else {
            if field["required"] == true {
                return Err(MutationError::InvalidArguments);
            }
            continue;
        };
        if let Some(limit) = field["maximumCount"].as_u64()
            && value.as_array().is_some_and(|a| a.len() as u64 > limit)
        {
            return Err(MutationError::InvalidArguments);
        }
        let kind = field["type"]["kind"]
            .as_str()
            .ok_or(MutationError::InvalidDefinition)?;
        let valid = match kind {
            "scope" => value.as_object().is_some_and(|o| {
                o.len() == 1
                    && o.values()
                        .all(|v| v.as_str().is_some_and(|s| !s.is_empty()))
            }),
            "inputObject" => {
                validate_fields(
                    field["type"]["shape"]["fields"]
                        .as_array()
                        .ok_or(MutationError::InvalidDefinition)?,
                    value,
                )?;
                true
            }
            "identifier" => value.as_str().is_some_and(|s| {
                !s.is_empty()
                    && s.len() <= 256
                    && s.bytes()
                        .all(|c| c.is_ascii_alphanumeric() || c == b'-' || c == b'_')
            }),
            "string" | "date" | "dateTime" => value.is_string(),
            "boolean" => value.is_boolean(),
            "integer" => noko_plugin_wrike_core::checked_i64(value).is_ok(),
            "number" => value.is_number(),
            "identifierList" | "stringList" => value
                .as_array()
                .is_some_and(|a| a.iter().all(Value::is_string)),
            "enumeration" => field["type"]["values"]
                .as_array()
                .is_some_and(|values| values.contains(value)),
            _ => return Err(MutationError::InvalidDefinition),
        };
        if !valid {
            return Err(MutationError::InvalidArguments);
        }
    }
    Ok(())
}

/// Register all writer mutation fields.
pub fn register_write_resolvers<E: Executor + Send + Sync + 'static>(
    executor: Arc<E>,
    resolvers: &mut ResolverMap,
) -> Result<(), MutationError>
where
    E::Error: Send + 'static,
{
    register(executor, resolvers)
}

fn execute<E: Executor>(
    executor: &E,
    definition: &Value,
    arguments: Value,
) -> Result<Value, MutationError> {
    let id = definition["id"]
        .as_str()
        .ok_or(MutationError::InvalidDefinition)?;
    let response = executor.execute(id, arguments).map_err(|error| {
        if E::is_redaction_failure(&error) {
            MutationError::Redaction
        } else {
            MutationError::Execution
        }
    })?;
    let data = response
        .get("data")
        .and_then(Value::as_array)
        .ok_or(MutationError::InvalidResponse)?;
    if data.len() != 1 {
        return Err(MutationError::InvalidResponse);
    }
    let item = shape_object(&definition["result"]["shape"], &data[0])?;
    let field = definition["result"]["field"]
        .as_str()
        .ok_or(MutationError::InvalidDefinition)?;
    let mut result = Map::new();
    result.insert(field.to_owned(), item);
    Ok(Value::Object(result))
}

fn shape_object(shape: &Value, value: &Value) -> Result<Value, MutationError> {
    let source = value.as_object().ok_or(MutationError::InvalidResponse)?;
    let fields = shape["fields"]
        .as_array()
        .ok_or(MutationError::InvalidDefinition)?;
    let mut result = Map::new();
    for field in fields {
        let name = field["name"]
            .as_str()
            .ok_or(MutationError::InvalidDefinition)?;
        let upstream = field["upstreamName"]
            .as_str()
            .ok_or(MutationError::InvalidDefinition)?;
        let value = source.get(upstream).cloned().unwrap_or(Value::Null);
        if value.is_null() && field["required"] == true {
            return Err(MutationError::InvalidResponse);
        }
        let value = match field["type"]["kind"].as_str() {
            Some("object") if !value.is_null() => shape_object(&field["type"]["shape"], &value)?,
            Some("objectList") if !value.is_null() => Value::Array(
                value
                    .as_array()
                    .ok_or(MutationError::InvalidResponse)?
                    .iter()
                    .map(|v| shape_object(&field["type"]["shape"], v))
                    .collect::<Result<_, _>>()?,
            ),
            Some(_) => value,
            None => return Err(MutationError::InvalidDefinition),
        };
        result.insert(name.to_owned(), value);
    }
    Ok(Value::Object(result))
}
