use crate::{Document, Field, GqlValue, OperationKind, TypeRef};
use noko_plugin_apple_core::{AppleError, AppleOpKind, AppleRole, ErrorCode, authorize_apple_op};
use std::collections::BTreeMap;

/// An operation's accepted arguments and nested response fields.
#[derive(Debug, Clone, Default)]
pub struct FieldShape {
    pub arguments: BTreeMap<String, TypeRef>,
    pub fields: BTreeMap<String, FieldShape>,
}
/// Schema description for a named input type.
#[derive(Debug, Clone)]
pub enum NamedInputType {
    InputObject(BTreeMap<String, TypeRef>),
    Enum(Vec<String>),
    Scalar,
}
/// Schema information required by the subset validator.
pub trait SchemaView {
    fn root_field(&self, kind: OperationKind, name: &str) -> Option<FieldShape>;
    /// Describe a non-built-in named input type.
    fn named_input_type(&self, name: &str) -> Option<NamedInputType> {
        self.input_fields(name).map(NamedInputType::InputObject)
    }
    /// Field types for a named input object, when available.
    fn input_fields(&self, _name: &str) -> Option<BTreeMap<String, TypeRef>> {
        None
    }
}
#[derive(Debug, Clone)]
pub struct ValidatedOperation {
    pub document: Document,
}
fn invalid(message: &str) -> AppleError {
    AppleError::coded(ErrorCode::GraphqlValidationError, message)
}
fn selections(fields: &[Field], shapes: &BTreeMap<String, FieldShape>) -> Result<(), AppleError> {
    let mut keys = std::collections::BTreeSet::new();
    for field in fields {
        if !keys.insert(field.response_key()) {
            return Err(invalid("duplicate response key"));
        }
        if !field.arguments.is_empty() {
            return Err(invalid("nested arguments are unsupported"));
        }
        let shape = shapes
            .get(&field.name)
            .ok_or_else(|| invalid("unknown selection field"))?;
        if field.selection.is_empty() != shape.fields.is_empty() {
            return Err(invalid("selection shape mismatch"));
        }
        selections(&field.selection, &shape.fields)?;
    }
    Ok(())
}
fn variables_declared(value: &GqlValue, doc: &Document) -> bool {
    match value {
        GqlValue::Variable(name) => doc.variables.iter().any(|def| def.name == *name),
        GqlValue::List(values) => values.iter().all(|value| variables_declared(value, doc)),
        GqlValue::Object(fields) => fields
            .iter()
            .all(|(_, value)| variables_declared(value, doc)),
        _ => true,
    }
}

/// Validate the role and the requested schema fields before execution.
pub fn validate(
    role: AppleRole,
    doc: &Document,
    schema: &dyn SchemaView,
) -> Result<ValidatedOperation, AppleError> {
    let op = if doc.kind == OperationKind::Mutation {
        AppleOpKind::Mutation
    } else {
        AppleOpKind::Query
    };
    if !authorize_apple_op(role, op) {
        return Err(AppleError::coded(
            ErrorCode::WriteDisabledInReader,
            "mutation is disabled for reader",
        ));
    }
    let mut keys = std::collections::BTreeSet::new();
    for field in &doc.fields {
        if !keys.insert(field.response_key()) {
            return Err(invalid("duplicate response key"));
        }
        let shape = schema
            .root_field(doc.kind, &field.name)
            .ok_or_else(|| invalid("unknown root field"))?;
        for (name, value) in &field.arguments {
            if !variables_declared(value, doc) {
                return Err(invalid("undeclared variable"));
            }
            if !shape.arguments.contains_key(name) {
                return Err(invalid("unknown argument"));
            }
        }
        for (name, ty) in &shape.arguments {
            if ty.is_required() && !field.arguments.iter().any(|(arg, _)| arg == name) {
                return Err(invalid("missing required argument"));
            }
        }
        if field.selection.is_empty() != shape.fields.is_empty() {
            return Err(invalid("selection shape mismatch"));
        }
        selections(&field.selection, &shape.fields)?;
    }
    Ok(ValidatedOperation {
        document: doc.clone(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{GqlLimits, parse_document};

    struct Schema;
    impl SchemaView for Schema {
        fn root_field(&self, _: OperationKind, name: &str) -> Option<FieldShape> {
            (name == "probe").then(|| FieldShape {
                arguments: BTreeMap::from([("input".into(), TypeRef::Named("String".into()))]),
                ..Default::default()
            })
        }
    }

    #[test]
    fn rejects_nested_undeclared_variable() {
        let doc = parse_document(
            "query { probe(input: {name: [$missing]}) }",
            &GqlLimits::default(),
        )
        .unwrap();
        assert!(validate(AppleRole::Full, &doc, &Schema).is_err());
    }
}
