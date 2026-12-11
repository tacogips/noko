//! Deterministic validation and cumulative input budget accounting.

use super::{
    GraphqlError, LIMIT_CONTAINER_ENTRIES, LIMIT_DEPTH, LIMIT_INPUT_VALUE_NODES,
    ast::{Document, Field, GqlValue},
    coerce::value_to_json,
};
use crate::catalog::{Catalog, NamedTypeKind, OperationKind, TypeRef, check_variable};
use crate::error::ResourceLimitKind;
use serde_json::{Map, Value};
use std::collections::{BTreeMap, BTreeSet};

#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub mod formal_hooks {
    use super::{Catalog, GraphqlError, TypeRef, Value};

    pub fn json_nodes(value: &Value, total: &mut usize) -> Result<(), GraphqlError> {
        super::json_nodes(value, total)
    }

    pub fn default_nodes(
        value: Option<&Value>,
        ty: &TypeRef,
        catalog: &Catalog,
        nodes: &mut usize,
        depth: usize,
    ) -> Result<(), GraphqlError> {
        super::default_nodes(value, ty, catalog, nodes, depth)
    }
}

fn json_nodes(value: &Value, total: &mut usize) -> Result<(), GraphqlError> {
    let mut stack = vec![(value, 1)];
    while let Some((item, depth)) = stack.pop() {
        if depth > LIMIT_DEPTH {
            return Err(GraphqlError::resource(ResourceLimitKind::Depth));
        }
        *total = total.saturating_add(1);
        if *total > LIMIT_INPUT_VALUE_NODES {
            return Err(GraphqlError::resource(ResourceLimitKind::InputValueNodes));
        }
        match item {
            Value::Array(items) => {
                if items.len() > LIMIT_CONTAINER_ENTRIES {
                    return Err(GraphqlError::resource(ResourceLimitKind::ContainerEntries));
                }
                stack.extend(items.iter().map(|value| (value, depth + 1)));
            }
            Value::Object(items) => {
                if items.len() > LIMIT_CONTAINER_ENTRIES {
                    return Err(GraphqlError::resource(ResourceLimitKind::ContainerEntries));
                }
                stack.extend(items.values().map(|value| (value, depth + 1)));
            }
            _ => {}
        }
    }
    Ok(())
}
fn default_nodes(
    value: Option<&Value>,
    ty: &TypeRef,
    catalog: &Catalog,
    nodes: &mut usize,
    depth: usize,
) -> Result<(), GraphqlError> {
    if depth > LIMIT_DEPTH {
        return Err(GraphqlError::resource(ResourceLimitKind::Depth));
    }
    match ty {
        TypeRef::NonNull(inner) => default_nodes(value, inner, catalog, nodes, depth),
        TypeRef::List(inner) => {
            if let Some(Value::Array(values)) = value {
                for value in values {
                    default_nodes(Some(value), inner, catalog, nodes, depth + 1)?;
                }
            } else if let Some(value) = value {
                default_nodes(Some(value), inner, catalog, nodes, depth + 1)?;
            }
            Ok(())
        }
        TypeRef::Named(name) => {
            let Some(Value::Object(object)) = value else {
                return Ok(());
            };
            let Some(typ) = catalog.named_type(name) else {
                return Ok(());
            };
            let NamedTypeKind::InputObject { input_fields } = &typ.kind else {
                return Ok(());
            };
            let mut seen = BTreeSet::new();
            for field in input_fields {
                if !seen.insert(&field.name) {
                    continue;
                }
                let present = object.get(&field.name);
                if present.is_none() {
                    if let Some(default) = &field.default_value {
                        json_nodes(default, nodes)?;
                        default_nodes(Some(default), &field.ty, catalog, nodes, depth + 1)?;
                    }
                } else {
                    default_nodes(present, &field.ty, catalog, nodes, depth + 1)?;
                }
            }
            Ok(())
        }
    }
}
fn compatible(variable: &TypeRef, argument: &TypeRef) -> bool {
    match (variable, argument) {
        (TypeRef::NonNull(a), TypeRef::NonNull(b)) | (TypeRef::List(a), TypeRef::List(b)) => {
            compatible(a, b)
        }
        (TypeRef::NonNull(a), b) => compatible(a, b),
        (TypeRef::Named(a), TypeRef::Named(b)) => a == b,
        _ => false,
    }
}
fn validate_literal(
    value: &GqlValue,
    ty: &TypeRef,
    catalog: &Catalog,
    definitions: &BTreeMap<&str, &super::ast::VariableDefinition>,
    has_default: bool,
) -> Result<(), GraphqlError> {
    if let GqlValue::Variable(name) = value {
        if let Some(def) = definitions.get(name.as_str()) {
            let nullable_at_required = match (&def.ty, ty) {
                (TypeRef::NonNull(_), _) => false,
                (variable, TypeRef::NonNull(inner)) => {
                    let variable_default = def
                        .default_value
                        .as_ref()
                        .is_some_and(|v| !matches!(v, GqlValue::Null));
                    (variable_default || has_default) && compatible(variable, inner)
                }
                _ => false,
            };
            if !compatible(&def.ty, ty) && !nullable_at_required {
                return Err(GraphqlError::new(
                    "VARIABLE_TYPE",
                    "variable type does not match argument",
                ));
            }
        }
        return Ok(());
    }
    match ty {
        TypeRef::NonNull(inner) => {
            validate_literal(value, inner, catalog, definitions, has_default)
        }
        TypeRef::List(inner) => {
            if let GqlValue::List(values) = value {
                for value in values {
                    validate_literal(value, inner, catalog, definitions, false)?;
                }
                Ok(())
            } else {
                validate_literal(value, inner, catalog, definitions, false)
            }
        }
        TypeRef::Named(name) => {
            if let Some(named) = catalog.named_type(name) {
                match (&named.kind, value) {
                    (NamedTypeKind::Enumeration { .. }, GqlValue::String(_)) => {
                        return Err(GraphqlError::new(
                            "VARIABLE_TYPE",
                            "enumeration literal must be unquoted",
                        ));
                    }
                    (NamedTypeKind::InputObject { input_fields }, GqlValue::Object(fields)) => {
                        for (name, value) in fields {
                            if let Some(def) = input_fields.iter().find(|def| def.name == *name) {
                                validate_literal(
                                    value,
                                    &def.ty,
                                    catalog,
                                    definitions,
                                    def.default_value.is_some(),
                                )?;
                            }
                        }
                    }
                    _ => {}
                }
            }
            Ok(())
        }
    }
}
fn argument_nodes(fields: &[Field]) -> usize {
    fields
        .iter()
        .map(|field| {
            field
                .arguments
                .iter()
                .map(|(_, value)| value.node_count())
                .sum::<usize>()
                + argument_nodes(&field.selection)
        })
        .sum()
}
fn variables_in(value: &GqlValue, used: &mut BTreeSet<String>) {
    match value {
        GqlValue::Variable(name) => {
            used.insert(name.clone());
        }
        GqlValue::List(values) => {
            for value in values {
                variables_in(value, used);
            }
        }
        GqlValue::Object(fields) => {
            for (_, value) in fields {
                variables_in(value, used);
            }
        }
        _ => {}
    }
}
fn collect_uses(fields: &[Field], used: &mut BTreeSet<String>) {
    for field in fields {
        for (_, value) in &field.arguments {
            variables_in(value, used);
        }
        collect_uses(&field.selection, used);
    }
}
fn validate_selection(
    fields: &[Field],
    ty: &TypeRef,
    catalog: &Catalog,
) -> Result<(), GraphqlError> {
    let named = catalog.named_type(ty.named());
    let object = match named.map(|t| &t.kind) {
        Some(NamedTypeKind::Object { fields }) => Some(fields),
        _ => None,
    };
    match (object, fields.is_empty()) {
        (Some(_), true) | (None, false) => {
            return Err(GraphqlError::new(
                "INVALID_SELECTION",
                "selection does not match result type",
            ));
        }
        _ => {}
    }
    if let Some(defs) = object {
        let mut keys = BTreeSet::new();
        for field in fields {
            if !keys.insert(field.response_key()) {
                return Err(GraphqlError::new(
                    "DUPLICATE_ALIAS",
                    "duplicate selection alias",
                ));
            }
            let def = defs
                .iter()
                .find(|item| item.name == field.name)
                .ok_or_else(|| {
                    GraphqlError::new(
                        "INVALID_SELECTION",
                        format!("unknown field '{}'", field.name),
                    )
                })?;
            validate_selection(&field.selection, &def.ty, catalog)?;
        }
    }
    Ok(())
}
fn nested_arguments(fields: &[Field]) -> bool {
    fields
        .iter()
        .any(|f| !f.arguments.is_empty() || nested_arguments(&f.selection))
}

pub fn validate(
    document: &Document,
    variables: &Map<String, Value>,
    catalog: &Catalog,
) -> Result<(), GraphqlError> {
    let mut nodes = argument_nodes(&document.fields)
        + document
            .variables
            .iter()
            .filter_map(|v| v.default_value.as_ref())
            .map(GqlValue::node_count)
            .sum::<usize>();
    if nodes > LIMIT_INPUT_VALUE_NODES {
        return Err(GraphqlError::resource(ResourceLimitKind::InputValueNodes));
    }
    for value in variables.values() {
        json_nodes(value, &mut nodes)?;
    }
    // Count defaults before semantic validation, without charging supplied values twice.
    let mut budget_vars = variables.clone();
    for var in &document.variables {
        if !budget_vars.contains_key(&var.name)
            && let Some(default) = &var.default_value
            && let Ok(value) = value_to_json(default, &budget_vars)
        {
            budget_vars.insert(var.name.clone(), value);
        }
    }
    for field in &document.fields {
        if let Some(operation) = catalog.operation(document.kind, &field.name) {
            let mut seen = BTreeSet::new();
            for arg in &operation.args {
                if !seen.insert(&arg.name) {
                    continue;
                }
                let supplied = field
                    .arguments
                    .iter()
                    .find(|(name, _)| *name == arg.name)
                    .and_then(|(_, value)| value_to_json(value, &budget_vars).ok());
                let chosen = supplied.as_ref().or(arg.default_value.as_ref());
                if supplied.is_none()
                    && let Some(default) = &arg.default_value
                {
                    json_nodes(default, &mut nodes)?;
                }
                default_nodes(chosen, &arg.ty, catalog, &mut nodes, 1)?;
            }
        }
    }
    let mut defs = BTreeMap::new();
    for variable in &document.variables {
        if defs.insert(variable.name.as_str(), variable).is_some() {
            return Err(GraphqlError::new(
                "DUPLICATE_VARIABLE",
                "duplicate variable",
            ));
        }
    }
    let mut aliases = BTreeSet::new();
    for field in &document.fields {
        if !aliases.insert(field.response_key()) {
            return Err(GraphqlError::new("DUPLICATE_ALIAS", "duplicate root alias"));
        }
        let mut args = BTreeSet::new();
        for (name, _) in &field.arguments {
            if !args.insert(name) {
                return Err(GraphqlError::new(
                    "DUPLICATE_ARGUMENT",
                    "duplicate argument",
                ));
            }
        }
    }
    for field in &document.fields {
        if catalog.operation(document.kind, &field.name).is_none() {
            return Err(GraphqlError::new(
                "UNKNOWN_FIELD",
                format!("unknown field '{}'", field.name),
            ));
        }
    }
    if document.kind == OperationKind::Mutation && document.fields.len() > 1 {
        return Err(GraphqlError::new(
            "MULTIPLE_MUTATIONS",
            "only one mutation is allowed",
        ));
    }
    if document
        .fields
        .iter()
        .any(|field| nested_arguments(&field.selection))
    {
        return Err(GraphqlError::new(
            "INVALID_SELECTION",
            "nested arguments are unsupported",
        ));
    }
    let mut used = BTreeSet::new();
    collect_uses(&document.fields, &mut used);
    for name in variables.keys() {
        if !defs.contains_key(name.as_str()) {
            return Err(GraphqlError::new(
                "UNKNOWN_VARIABLE",
                format!("unknown variable '{name}'"),
            ));
        }
    }
    for name in defs.keys() {
        if !used.contains(*name) {
            return Err(GraphqlError::new(
                "UNUSED_VARIABLE",
                format!("unused variable '{name}'"),
            ));
        }
    }
    for name in &used {
        if !defs.contains_key(name.as_str()) {
            return Err(GraphqlError::new(
                "UNDECLARED_VARIABLE",
                format!("undeclared variable '{name}'"),
            ));
        }
    }
    let mut bound = variables.clone();
    for (name, def) in &defs {
        if !bound.contains_key(*name) {
            if let Some(default) = &def.default_value {
                bound.insert((*name).to_owned(), value_to_json(default, &bound)?);
            } else if def.ty.is_required() {
                return Err(GraphqlError::new(
                    "MISSING_VARIABLE",
                    format!("missing variable '{name}'"),
                ));
            }
        }
        if let Some(value) = bound.get(*name) {
            check_variable(value, &def.ty, catalog).map_err(|_| {
                GraphqlError::new("VARIABLE_TYPE", format!("invalid variable '{name}'"))
            })?;
        }
    }
    for field in &document.fields {
        let Some(operation) = catalog.operation(document.kind, &field.name) else {
            return Err(GraphqlError::new("UNKNOWN_FIELD", "unknown field"));
        };
        for (name, value) in &field.arguments {
            let arg = operation
                .args
                .iter()
                .find(|arg| arg.name == *name)
                .ok_or_else(|| {
                    GraphqlError::new("UNKNOWN_ARGUMENT", format!("unknown argument '{name}'"))
                })?;
            validate_literal(value, &arg.ty, catalog, &defs, arg.default_value.is_some())?;
            if let GqlValue::Variable(variable) = value
                && !bound.contains_key(variable)
            {
                if arg.default_value.is_some() || !arg.ty.is_required() {
                    continue;
                }
                return Err(GraphqlError::new(
                    "MISSING_ARGUMENT",
                    format!("missing argument '{name}'"),
                ));
            }
            let value = value_to_json(value, &bound)?;
            check_variable(&value, &arg.ty, catalog).map_err(|_| {
                GraphqlError::new("VARIABLE_TYPE", format!("invalid argument '{name}'"))
            })?;
        }
        let mut seen = BTreeSet::new();
        for arg in &operation.args {
            if !seen.insert(&arg.name) {
                continue;
            }
            if field.arguments.iter().any(|(name, _)| *name == arg.name) {
                continue;
            }
            if arg.default_value.is_none() && arg.ty.is_required() {
                return Err(GraphqlError::new(
                    "MISSING_ARGUMENT",
                    format!("missing argument '{}'", arg.name),
                ));
            }
        }
        let result_type = operation
            .result_type
            .as_ref()
            .ok_or_else(|| GraphqlError::new("UNKNOWN_FIELD", "missing result type"))?;
        validate_selection(&field.selection, result_type, catalog)?;
    }
    Ok(())
}
