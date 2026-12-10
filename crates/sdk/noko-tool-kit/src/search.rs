use crate::error::KitError;

pub fn validate_search_pattern(pattern: &str) -> Result<(), KitError> {
    compile_search_pattern(pattern).map(|_| ())
}

fn compile_search_pattern(pattern: &str) -> Result<regex::Regex, KitError> {
    let invalid = || KitError::InvalidSearchPattern(pattern.to_owned());
    if pattern.len() > 256 {
        return Err(invalid());
    }
    let mut stack = 0_usize;
    let mut class = false;
    let mut escaped = false;
    let mut questions = 0;
    let mut prior_close = false;
    let mut prior_open = false;
    for ch in pattern.chars() {
        if escaped {
            if ch.is_ascii_digit() || ch == 'k' || ch == 'g' {
                return Err(invalid());
            }
            escaped = false;
            prior_close = false;
            continue;
        }
        if ch == '\\' {
            escaped = true;
            continue;
        }
        if class {
            if ch == ']' {
                class = false;
            }
            continue;
        }
        match ch {
            '[' => class = true,
            ']' => return Err(invalid()),
            '(' => {
                stack += 1;
            }
            ')' => {
                if stack == 0 {
                    return Err(invalid());
                }
                stack -= 1;
            }
            '|' if stack > 0 => return Err(invalid()),
            '*' | '+' | '{' | '}' => return Err(invalid()),
            '?' => {
                questions += 1;
                if questions > 1 || prior_close || prior_open {
                    return Err(invalid());
                }
            }
            _ => {}
        }
        prior_close = ch == ')';
        prior_open = ch == '(';
    }
    if escaped || class || stack > 0 {
        return Err(invalid());
    }
    regex::Regex::new(pattern).map_err(|_| invalid())
}

use crate::catalog::{Catalog, DefinitionKind, NamedTypeKind, OperationKind};
use std::collections::BTreeSet;
#[derive(Debug, Clone, Default)]
pub struct SearchOptions {
    pub kinds: Vec<DefinitionKind>,
    pub include_referenced_types: bool,
    pub limit: Option<usize>,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SearchResult {
    pub name: String,
    pub kind: DefinitionKind,
    pub is_exact: bool,
    pub reason: Option<String>,
}
fn type_kind(ty: &NamedTypeKind) -> DefinitionKind {
    match ty {
        NamedTypeKind::Scalar => DefinitionKind::Scalar,
        NamedTypeKind::Enumeration { .. } => DefinitionKind::Enumeration,
        NamedTypeKind::InputObject { .. } => DefinitionKind::InputObject,
        NamedTypeKind::Object { .. } => DefinitionKind::Object,
    }
}
fn referenced(
    catalog: &Catalog,
    name: &str,
    seen: &mut BTreeSet<String>,
    result: &mut Vec<SearchResult>,
    op: &str,
    result_depth: Option<usize>,
) {
    if !seen.insert(name.to_owned()) {
        return;
    }
    let Some(ty) = catalog.named_type(name) else {
        return;
    };
    result.push(SearchResult {
        name: name.into(),
        kind: type_kind(&ty.kind),
        is_exact: false,
        reason: Some(format!("referenced-by:{op}")),
    });
    match &ty.kind {
        NamedTypeKind::InputObject { input_fields } => {
            for arg in input_fields {
                referenced(catalog, arg.ty.named(), seen, result, op, None);
            }
        }
        NamedTypeKind::Object { fields } if result_depth.unwrap_or(0) < 1 => {
            for field in fields {
                referenced(catalog, field.ty.named(), seen, result, op, Some(1));
            }
        }
        _ => {}
    }
}
pub fn search_schema(
    catalog: &Catalog,
    pattern: &str,
    options: &SearchOptions,
) -> Result<Vec<SearchResult>, KitError> {
    let re = compile_search_pattern(pattern)?;
    let mut direct = Vec::new();
    for op in &catalog.operations {
        let kind = match op.kind {
            OperationKind::Query => DefinitionKind::Query,
            OperationKind::Mutation => DefinitionKind::Mutation,
            OperationKind::Command => DefinitionKind::Command,
        };
        if re.is_match(&op.name) && (options.kinds.is_empty() || options.kinds.contains(&kind)) {
            direct.push(SearchResult {
                name: op.name.clone(),
                kind,
                is_exact: op.name == pattern,
                reason: None,
            });
        }
    }
    for ty in &catalog.types {
        let kind = type_kind(&ty.kind);
        if re.is_match(&ty.name) && (options.kinds.is_empty() || options.kinds.contains(&kind)) {
            direct.push(SearchResult {
                name: ty.name.clone(),
                kind,
                is_exact: ty.name == pattern,
                reason: None,
            });
        }
    }
    direct.sort_by(|a, b| {
        b.is_exact
            .cmp(&a.is_exact)
            .then_with(|| a.kind.order().cmp(&b.kind.order()))
            .then_with(|| a.name.cmp(&b.name))
    });
    if options.include_referenced_types {
        let mut seen: BTreeSet<String> = direct
            .iter()
            .filter(|r| r.kind.order() >= 3)
            .map(|r| r.name.clone())
            .collect();
        let mut extra = Vec::new();
        for item in &direct {
            for op in catalog.operations.iter().filter(|o| {
                o.name == item.name
                    && matches!(
                        (o.kind, item.kind),
                        (OperationKind::Query, DefinitionKind::Query)
                            | (OperationKind::Mutation, DefinitionKind::Mutation)
                            | (OperationKind::Command, DefinitionKind::Command)
                    )
            }) {
                for arg in &op.args {
                    referenced(
                        catalog,
                        arg.ty.named(),
                        &mut seen,
                        &mut extra,
                        &op.name,
                        None,
                    );
                }
                if let Some(ty) = &op.result_type {
                    referenced(
                        catalog,
                        ty.named(),
                        &mut seen,
                        &mut extra,
                        &op.name,
                        Some(0),
                    );
                }
            }
        }
        direct.extend(extra);
    }
    if let Some(limit) = options.limit {
        direct.truncate(limit);
    }
    Ok(direct)
}
