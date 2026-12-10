use crate::document::{argument_value, valid_schema_type};
use crate::{
    GqlLimits, GqlValue, OperationKind, SchemaView, coerce_variables, parse_document, validate,
};
use noko_plugin_apple_core::{AppleError, AppleRole, ErrorCode};
use noko_tool_kit::graphql::projection;
use serde_json::{Map, Value};

/// Synchronous root field resolver.
pub trait ResolverRegistry {
    fn contains(&self, kind: OperationKind, field: &str) -> bool;
    fn resolve(
        &self,
        kind: OperationKind,
        field: &str,
        args: Map<String, Value>,
    ) -> Result<Value, AppleError>;
}
#[derive(Debug, Clone)]
pub struct GqlResponse {
    pub data: Option<Value>,
    pub errors: Vec<AppleError>,
}
fn fail(error: AppleError) -> GqlResponse {
    GqlResponse {
        data: None,
        errors: vec![error],
    }
}
/// Parse, authorize, validate, and execute fields serially.
pub fn execute(
    role: AppleRole,
    source: &str,
    variables: &Map<String, Value>,
    schema: &dyn SchemaView,
    registry: &dyn ResolverRegistry,
) -> GqlResponse {
    let doc = match parse_document(source, &GqlLimits::default()) {
        Ok(doc) => doc,
        Err(e) => return fail(e),
    };
    if let Err(e) = validate(role, &doc, schema) {
        return fail(e);
    }
    let variables = match coerce_variables(&doc.variables, variables) {
        Ok(v) => v,
        Err(e) => return fail(e),
    };
    for def in &doc.variables {
        if let Some(value) = variables.get(&def.name)
            && !valid_schema_type(value, &def.ty, schema, 0)
        {
            return fail(
                AppleError::coded(ErrorCode::GraphqlValidationError, "variable type mismatch")
                    .with_detail("variable", &def.name),
            );
        }
    }
    let mut prepared = Vec::new();
    for field in &doc.fields {
        let Some(shape) = schema.root_field(doc.kind, &field.name) else {
            return fail(AppleError::coded(
                ErrorCode::GraphqlValidationError,
                "unknown root field",
            ));
        };
        if !registry.contains(doc.kind, &field.name) {
            return fail(AppleError::coded(
                ErrorCode::GraphqlValidationError,
                "unknown resolver",
            ));
        }
        let mut args = Map::new();
        for (name, value) in &field.arguments {
            if let GqlValue::Variable(variable) = value
                && !variables.contains_key(variable)
                && doc.variables.iter().any(|def| def.name == *variable)
            {
                continue;
            }
            let value = match argument_value(value, &variables) {
                Ok(v) => v,
                Err(e) => return fail(e),
            };
            if !shape
                .arguments
                .get(name)
                .is_some_and(|ty| valid_schema_type(&value, ty, schema, 0))
            {
                return fail(AppleError::coded(
                    ErrorCode::GraphqlValidationError,
                    "argument type mismatch",
                ));
            }
            args.insert(name.clone(), value);
        }
        if shape
            .arguments
            .iter()
            .any(|(name, ty)| ty.is_required() && !args.contains_key(name))
        {
            return fail(AppleError::coded(
                ErrorCode::GraphqlValidationError,
                "missing required argument",
            ));
        }
        prepared.push((field, args));
    }
    let mut data = Map::new();
    let mut errors = Vec::new();
    for (field, args) in prepared {
        let result = registry
            .resolve(doc.kind, &field.name, args)
            .and_then(|value| {
                projection::check_result(&value).map_err(|message| {
                    AppleError::coded(ErrorCode::GraphqlValidationError, message)
                })?;
                projection::project(&value, &field.selection).map_err(|message| {
                    AppleError::coded(ErrorCode::GraphqlValidationError, message)
                })
            });
        let value = match result {
            Ok(value) => value,
            Err(error) => {
                errors.push(error.with_detail("field", field.response_key()));
                Value::Null
            }
        };
        data.insert(field.response_key().to_owned(), value);
    }
    GqlResponse {
        data: Some(Value::Object(data)),
        errors,
    }
}
