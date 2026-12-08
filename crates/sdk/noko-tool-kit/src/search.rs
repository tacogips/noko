use crate::error::KitError;
use regex::{Regex, RegexBuilder};

/// Longest accepted search pattern, in bytes.
pub const MAX_SEARCH_PATTERN_BYTES: usize = 256;
/// Largest compiled program, and lazy DFA cache, a search pattern may use, in bytes.
const MAX_SEARCH_REGEX_BYTES: usize = 1 << 20;

/// Matching is linear in the input, so only the pattern length and compiled size are bounded.
fn compile_search_pattern(pattern: &str) -> Result<Regex, KitError> {
    let invalid = || KitError::InvalidSearchPattern(pattern.to_owned());
    if pattern.len() > MAX_SEARCH_PATTERN_BYTES {
        return Err(invalid());
    }
    RegexBuilder::new(pattern)
        .size_limit(MAX_SEARCH_REGEX_BYTES)
        .dfa_size_limit(MAX_SEARCH_REGEX_BYTES)
        .build()
        .map_err(|_| invalid())
}

/// Check that a pattern is a Rust `regex` expression within the search limits.
///
/// # Errors
/// [`KitError::InvalidSearchPattern`] for a pattern that is too long, does not parse, or
/// compiles to an oversized program.
pub fn validate_search_pattern(pattern: &str) -> Result<(), KitError> {
    compile_search_pattern(pattern).map(drop)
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
