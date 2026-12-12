use crate::{
    catalog::{Catalog, NamedTypeKind, Operation, OperationKind, check_variable},
    error::KitError,
};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};
pub const MAX_DEFAULT_SELECTION_DEPTH: usize = 3;
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Selection {
    Default,
    Fields(Vec<String>),
    Raw(String),
}
#[derive(Debug, Clone, PartialEq)]
pub struct OperationRequest {
    pub operation: String,
    pub variables: BTreeMap<String, Value>,
    pub selection: Selection,
}
pub type BoundVariables = BTreeMap<String, Value>;
fn op<'a>(catalog: &'a Catalog, req: &OperationRequest) -> Result<&'a Operation, KitError> {
    catalog
        .operations
        .iter()
        .find(|x| x.name == req.operation)
        .ok_or_else(|| KitError::UnknownOperation(req.operation.clone()))
}
pub fn bind_variables(
    catalog: &Catalog,
    req: &OperationRequest,
) -> Result<BoundVariables, KitError> {
    let operation = op(catalog, req)?;
    for key in req.variables.keys() {
        if !operation.args.iter().any(|a| &a.name == key) {
            return Err(KitError::UnknownVariable(key.clone()));
        }
    }
    let mut seen = BTreeSet::new();
    for arg in &operation.args {
        if !seen.insert(&arg.name) {
            continue;
        }
        match req.variables.get(&arg.name) {
            None | Some(Value::Null) if arg.ty.is_required() && arg.default_value.is_none() => {
                return Err(KitError::MissingRequiredVariable(arg.name.clone()));
            }
            Some(v) => check_variable(v, &arg.ty, catalog)?,
            None => {}
        }
    }
    Ok(req.variables.clone())
}
#[derive(Default)]
struct SelectionNode {
    name: String,
    children: Vec<SelectionNode>,
}
fn default_fields(
    catalog: &Catalog,
    name: &str,
    depth: usize,
    ancestors: &mut BTreeSet<String>,
) -> Vec<SelectionNode> {
    if depth >= MAX_DEFAULT_SELECTION_DEPTH || !ancestors.insert(name.to_owned()) {
        return Vec::new();
    }
    let mut result = Vec::new();
    if let Some(ty) = catalog.named_type(name)
        && let NamedTypeKind::Object { fields } = &ty.kind
    {
        for field in fields {
            if field
                .args
                .iter()
                .any(|a| a.ty.is_required() && a.default_value.is_none())
            {
                continue;
            }
            let object = catalog
                .named_type(field.ty.named())
                .is_some_and(|t| matches!(t.kind, NamedTypeKind::Object { .. }));
            let children = if object {
                default_fields(catalog, field.ty.named(), depth + 1, ancestors)
            } else {
                Vec::new()
            };
            if !object || !children.is_empty() {
                result.push(SelectionNode {
                    name: field.name.clone(),
                    children,
                });
            }
        }
    }
    ancestors.remove(name);
    result
}
fn add_path(
    catalog: &Catalog,
    type_name: &str,
    parts: &[&str],
    nodes: &mut Vec<SelectionNode>,
    ancestors: &mut BTreeSet<String>,
) -> Result<(), KitError> {
    if parts.is_empty() || parts[0].is_empty() || !ancestors.insert(type_name.to_owned()) {
        return Err(KitError::InvalidSelectionPath(parts.join(".")));
    }
    let result = (|| {
        let ty = catalog
            .named_type(type_name)
            .ok_or_else(|| KitError::InvalidSelectionPath(parts.join(".")))?;
        let NamedTypeKind::Object { fields } = &ty.kind else {
            return Err(KitError::InvalidSelectionPath(parts.join(".")));
        };
        let field = fields
            .iter()
            .find(|f| f.name == parts[0])
            .ok_or_else(|| KitError::InvalidSelectionPath(parts.join(".")))?;
        if field
            .args
            .iter()
            .any(|a| a.ty.is_required() && a.default_value.is_none())
        {
            return Err(KitError::InvalidSelectionPath(parts.join(".")));
        }
        let object = catalog
            .named_type(field.ty.named())
            .is_some_and(|t| matches!(t.kind, NamedTypeKind::Object { .. }));
        let index = nodes
            .iter()
            .position(|n| n.name == field.name)
            .unwrap_or_else(|| {
                nodes.push(SelectionNode {
                    name: field.name.clone(),
                    children: Vec::new(),
                });
                nodes.len() - 1
            });
        if parts.len() > 1 {
            if !object {
                return Err(KitError::InvalidSelectionPath(parts.join(".")));
            }
            add_path(
                catalog,
                field.ty.named(),
                &parts[1..],
                &mut nodes[index].children,
                ancestors,
            )?;
        } else if object && nodes[index].children.is_empty() {
            nodes[index].children = default_fields(catalog, field.ty.named(), 0, ancestors);
            if nodes[index].children.is_empty() {
                return Err(KitError::EmptySelection);
            }
        }
        Ok(())
    })();
    ancestors.remove(type_name);
    result
}
fn render_nodes(nodes: &[SelectionNode]) -> String {
    nodes
        .iter()
        .map(|n| {
            if n.children.is_empty() {
                n.name.clone()
            } else {
                format!("{} {{ {} }}", n.name, render_nodes(&n.children))
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}
fn selection(
    catalog: &Catalog,
    operation: &Operation,
    selection: &Selection,
) -> Result<String, KitError> {
    if let Selection::Raw(raw) = selection {
        return Ok(format!(" {{ {raw} }}"));
    }
    let Some(result) = &operation.result_type else {
        return Ok(String::new());
    };
    let is_object = catalog
        .named_type(result.named())
        .is_some_and(|t| matches!(t.kind, NamedTypeKind::Object { .. }));
    if !is_object {
        return if matches!(selection, Selection::Default) {
            Ok(String::new())
        } else {
            Err(KitError::InvalidSelectionPath(result.to_string()))
        };
    }
    let mut ancestors = BTreeSet::new();
    let nodes = match selection {
        Selection::Default => default_fields(catalog, result.named(), 0, &mut ancestors),
        Selection::Fields(paths) => {
            let mut nodes = Vec::new();
            for path in paths {
                let parts: Vec<_> = path.split('.').collect();
                add_path(catalog, result.named(), &parts, &mut nodes, &mut ancestors)?;
            }
            nodes
        }
        Selection::Raw(_) => unreachable!(),
    };
    if nodes.is_empty() {
        return Err(KitError::EmptySelection);
    }
    Ok(format!(" {{ {} }}", render_nodes(&nodes)))
}
pub fn build_document(catalog: &Catalog, req: &OperationRequest) -> Result<String, KitError> {
    let operation = op(catalog, req)?;
    if operation.kind == OperationKind::Command {
        return Err(KitError::CommandRequiresArgv(operation.name.clone()));
    }
    bind_variables(catalog, req)?;
    let mut seen = BTreeSet::new();
    let args: Vec<_> = operation
        .args
        .iter()
        .filter(|a| req.variables.contains_key(&a.name) && seen.insert(&a.name))
        .collect();
    let decl = args
        .iter()
        .map(|a| format!("${}: {}", a.name, a.ty))
        .collect::<Vec<_>>()
        .join(", ");
    let call = args
        .iter()
        .map(|a| format!("{}: ${}", a.name, a.name))
        .collect::<Vec<_>>()
        .join(", ");
    let vars = if decl.is_empty() {
        String::new()
    } else {
        format!("({decl})")
    };
    let call = if call.is_empty() {
        String::new()
    } else {
        format!("({call})")
    };
    let selection = selection(catalog, operation, &req.selection)?;
    let kind = if operation.kind == OperationKind::Query {
        "query"
    } else {
        "mutation"
    };
    let name = operation
        .name
        .split(|c: char| !c.is_ascii_alphanumeric())
        .filter(|s| !s.is_empty())
        .map(|s| {
            let mut cs = s.chars();
            cs.next().map_or_else(String::new, |c| {
                c.to_ascii_uppercase().to_string() + cs.as_str()
            })
        })
        .collect::<String>();
    Ok(format!(
        "{kind} {name}{vars} {{ {}{call}{selection} }}",
        operation.name
    ))
}
pub fn build_argv(catalog: &Catalog, req: &OperationRequest) -> Result<Vec<String>, KitError> {
    let operation = op(catalog, req)?;
    if operation.kind != OperationKind::Command {
        return Err(KitError::OperationRequiresDocument(operation.name.clone()));
    }
    bind_variables(catalog, req)?;
    let mut argv = operation
        .name
        .split_whitespace()
        .map(str::to_owned)
        .collect::<Vec<_>>();
    let mut seen = BTreeSet::new();
    for arg in &operation.args {
        if !seen.insert(&arg.name) {
            continue;
        }
        if let Some(v) = req.variables.get(&arg.name) {
            let flag = format!("--{}", arg.name.replace('_', "-"));
            let vals: Vec<&Value> = v.as_array().map_or_else(|| vec![v], |v| v.iter().collect());
            for value in vals {
                match value {
                    Value::Null | Value::Bool(false) => {}
                    Value::Bool(true) => argv.push(flag.clone()),
                    _ => {
                        argv.push(flag.clone());
                        argv.push(value.as_str().map_or_else(
                            || {
                                let mut value = value.clone();
                                value.sort_all_objects();
                                value.to_string()
                            },
                            str::to_owned,
                        ));
                    }
                }
            }
        }
    }
    Ok(argv)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::catalog::{ArgDef, TypeRef};

    #[test]
    fn argv_json_argument_sorts_nested_objects() {
        let catalog = Catalog {
            provider: "test".into(),
            tier: "test".into(),
            operations: vec![Operation {
                name: "send".into(),
                kind: OperationKind::Command,
                description: None,
                args: vec![ArgDef {
                    name: "payload".into(),
                    description: None,
                    ty: TypeRef::Named("JSON".into()),
                    default_value: None,
                }],
                result_type: None,
            }],
            types: Vec::new(),
        };
        let value: Value =
            serde_json::from_str(r#"{"z":{"z":1,"a":2},"a":[{"z":3,"a":4},{"z":5,"a":6}]}"#)
                .unwrap();
        let request = OperationRequest {
            operation: "send".into(),
            variables: BTreeMap::from([("payload".into(), value)]),
            selection: Selection::Default,
        };
        assert_eq!(
            build_argv(&catalog, &request).unwrap(),
            [
                "send",
                "--payload",
                r#"{"a":[{"a":4,"z":3},{"a":6,"z":5}],"z":{"a":2,"z":1}}"#,
            ]
        );
    }
}
