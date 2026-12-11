use std::collections::HashMap;

use async_graphql_parser::{
    parse_query,
    types::{
        DocumentOperations, ExecutableDocument, OperationDefinition, OperationType, Selection,
        SelectionSet,
    },
};

use crate::{RootKind, Scope, ScopePolicy, authorize_roots};

mod fragments;
mod limits;
mod routine;

pub(crate) use routine::authorize_routine_document;

/// Maximum HTTP body size for ordinary GraphQL operations.
pub const GRAPHQL_MAX_BODY_BYTES: usize = 2 * 1024 * 1024;
/// Maximum HTTP body size for a selected mutation containing only reportAttempt.
pub const GRAPHQL_MAX_REPORT_BODY_BYTES: usize = 5 * 1024 * 1024;
/// Maximum decoded report payload size enforced by the reportAttempt resolver.
pub const GRAPHQL_MAX_DECODED_REPORT_BYTES: usize = 4 * 1024 * 1024;

/// The outer HTTP envelope information used to admit an executable document.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GraphqlPreflight {
    pub raw_body_bytes: usize,
    pub operation_name: Option<String>,
}

/// Request admission failure. No submitted field names or document text is exposed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
#[non_exhaustive]
pub enum GraphqlError {
    #[error("PAYLOAD_TOO_LARGE")]
    PayloadTooLarge,
    #[error("invalid GraphQL document")]
    InvalidDocument,
    #[error("GraphQL document exceeds its complexity limit")]
    DocumentTooComplex,
    #[error("GraphQL operation name is missing, ambiguous, or unknown")]
    OperationSelection,
    #[error("scope_insufficient")]
    ScopeInsufficient,
    #[error("authentication_required")]
    AuthenticationRequired,
}

/// Admit an executable request before its schema validation and execution.
///
/// The selected operation determines the envelope limit. Authorization
/// inspects root fields of every operation, including non-selected operations.
/// Aliases, type conditions and directives do not change authority.
pub fn validate_document(
    input: &GraphqlPreflight,
    document: &str,
    scope: Scope,
    policy: &dyn ScopePolicy,
) -> Result<(), GraphqlError> {
    admit_document(input, document, scope, policy).map(|_| ())
}

pub(crate) fn admit_document(
    input: &GraphqlPreflight,
    document: &str,
    scope: Scope,
    policy: &dyn ScopePolicy,
) -> Result<ExecutableDocument, GraphqlError> {
    let (parsed, authorized) =
        admit_document_with_authorization(input, document, |kind, field| {
            authorize_roots([(kind, field)], scope, policy).is_ok()
        })?;
    if !authorized {
        return Err(GraphqlError::ScopeInsufficient);
    }
    Ok(parsed)
}

/// Apply the structural limits and report whether `allows` accepted every root
/// of every operation. The caller supplies the authority for its principal.
pub(crate) fn admit_document_with_authorization(
    input: &GraphqlPreflight,
    document: &str,
    allows: impl Fn(RootKind, &str) -> bool,
) -> Result<(ExecutableDocument, bool), GraphqlError> {
    let body_bytes = input.raw_body_bytes.max(document.len());
    if body_bytes > GRAPHQL_MAX_REPORT_BODY_BYTES {
        return Err(GraphqlError::PayloadTooLarge);
    }
    limits::lexical_budget(document.as_bytes())?;
    let parsed = parse_query(document).map_err(|_| GraphqlError::InvalidDocument)?;
    let selected = select(&parsed.operations, input.operation_name.as_deref())?;
    let fragments = fragments::validate(&parsed)?;
    let mut summaries_by_kind = HashMap::new();
    let mut selected_is_report = false;
    let mut authorized = true;
    for (_, operation) in parsed.operations.iter() {
        let operation = &operation.node;
        let kind = match operation.ty {
            OperationType::Query => RootKind::Query,
            OperationType::Mutation => RootKind::Mutation,
            OperationType::Subscription => {
                authorized = false;
                continue;
            }
        };
        let summaries = summaries_by_kind.entry(kind).or_insert_with(|| {
            let mut summaries = HashMap::new();
            for &(name, selection) in &fragments {
                let summary = root_summary(selection, kind, &allows, &summaries);
                summaries.insert(name, summary);
            }
            summaries
        });
        let summary = root_summary(&operation.selection_set.node, kind, &allows, summaries);
        authorized &= summary.authorized;
        if std::ptr::eq(selected, operation) {
            selected_is_report =
                kind == RootKind::Mutation && summary.count == 1 && summary.only_reports;
        }
    }
    if !selected_is_report && body_bytes > GRAPHQL_MAX_BODY_BYTES {
        return Err(GraphqlError::PayloadTooLarge);
    }
    Ok((parsed, authorized))
}

/// Validate the decoded report payload length at the resolver boundary.
pub fn validate_decoded_report_size(bytes: usize) -> Result<(), GraphqlError> {
    if bytes > GRAPHQL_MAX_DECODED_REPORT_BYTES {
        return Err(GraphqlError::PayloadTooLarge);
    }
    Ok(())
}

fn select<'a>(
    operations: &'a DocumentOperations,
    name: Option<&str>,
) -> Result<&'a OperationDefinition, GraphqlError> {
    let mut entries = operations.iter();
    let selected = if let Some(name) = name {
        entries.find(|(candidate, _)| candidate.is_some_and(|candidate| candidate.as_str() == name))
    } else if entries.len() == 1 {
        entries.next()
    } else {
        None
    };
    selected
        .map(|(_, operation)| &operation.node)
        .ok_or(GraphqlError::OperationSelection)
}

#[derive(Clone, Copy)]
struct RootSummary {
    count: u8,
    only_reports: bool,
    authorized: bool,
}

impl RootSummary {
    fn merge(&mut self, other: Self) {
        self.count = (self.count + other.count).min(2);
        self.only_reports &= other.only_reports;
        self.authorized &= other.authorized;
    }
}

fn root_summary(
    root: &SelectionSet,
    kind: RootKind,
    allows: &impl Fn(RootKind, &str) -> bool,
    fragments: &HashMap<&str, RootSummary>,
) -> RootSummary {
    let mut summary = RootSummary {
        count: 0,
        only_reports: true,
        authorized: true,
    };
    let mut stack = vec![root];
    while let Some(selection) = stack.pop() {
        for item in &selection.items {
            match &item.node {
                Selection::Field(field) => {
                    let name = field.node.name.node.as_str();
                    summary.merge(RootSummary {
                        count: 1,
                        only_reports: name == "reportAttempt",
                        authorized: allows(kind, name),
                    });
                }
                Selection::InlineFragment(fragment) => {
                    stack.push(&fragment.node.selection_set.node);
                }
                Selection::FragmentSpread(spread) => {
                    summary.merge(fragments[spread.node.fragment_name.node.as_str()]);
                }
            }
        }
    }
    summary
}

/// Check every root of every operation against invocation-specific authority.
/// `document` has already passed fragment and complexity validation.
pub(crate) fn authorize_plugin_document(
    document: &ExecutableDocument,
    variables: &async_graphql::Variables,
    mut authorize: impl FnMut(&str, &str) -> Result<(), GraphqlError>,
) -> Result<(), GraphqlError> {
    use async_graphql::Value;

    for (_, operation) in document.operations.iter() {
        let operation = &operation.node;
        let mut nested = vec![&operation.selection_set.node];
        while let Some(selection) = nested.pop() {
            for item in &selection.items {
                match &item.node {
                    Selection::Field(field) => {
                        if field.node.name.node.as_str().starts_with("__") {
                            return Err(GraphqlError::ScopeInsufficient);
                        }
                        nested.push(&field.node.selection_set.node);
                    }
                    Selection::InlineFragment(fragment) => {
                        nested.push(&fragment.node.selection_set.node);
                    }
                    Selection::FragmentSpread(spread) => {
                        let fragment = document
                            .fragments
                            .get(&spread.node.fragment_name.node)
                            .ok_or(GraphqlError::InvalidDocument)?;
                        nested.push(&fragment.node.selection_set.node);
                    }
                }
            }
        }
        let mut stack = vec![&operation.selection_set.node];
        while let Some(selection) = stack.pop() {
            for item in &selection.items {
                match &item.node {
                    Selection::Field(field) => {
                        let field = &field.node;
                        let required = match (operation.ty, field.name.node.as_str()) {
                            (OperationType::Query, "plugin") => "plugin:read",
                            (OperationType::Mutation, "runPluginAction") => "plugin:run",
                            _ => return Err(GraphqlError::ScopeInsufficient),
                        };
                        let mut ids = field.arguments.iter().filter(|(name, _)| name.node == "id");
                        let value = &ids.next().ok_or(GraphqlError::ScopeInsufficient)?.1.node;
                        if ids.next().is_some() {
                            return Err(GraphqlError::ScopeInsufficient);
                        }
                        let value = value.clone().into_const_with(|name| {
                            let mut definitions = operation
                                .variable_definitions
                                .iter()
                                .filter(|definition| definition.node.name.node == name);
                            let definition =
                                definitions.next().ok_or(GraphqlError::ScopeInsufficient)?;
                            if definitions.next().is_some() {
                                return Err(GraphqlError::ScopeInsufficient);
                            }
                            variables
                                .get(name.as_str())
                                .or_else(|| {
                                    definition
                                        .node
                                        .default_value
                                        .as_ref()
                                        .map(|value| &value.node)
                                })
                                .cloned()
                                .ok_or(GraphqlError::ScopeInsufficient)
                        })?;
                        let Value::String(id) = value else {
                            return Err(GraphqlError::ScopeInsufficient);
                        };
                        authorize(required, &id)?;
                    }
                    Selection::InlineFragment(fragment) => {
                        stack.push(&fragment.node.selection_set.node);
                    }
                    Selection::FragmentSpread(spread) => {
                        let fragment = document
                            .fragments
                            .get(&spread.node.fragment_name.node)
                            .ok_or(GraphqlError::InvalidDocument)?;
                        stack.push(&fragment.node.selection_set.node);
                    }
                }
            }
        }
    }
    Ok(())
}

#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub fn formal_authorize_plugin_document(
    document: &ExecutableDocument,
    variables: &async_graphql::Variables,
    authorize: impl FnMut(&str, &str) -> Result<(), GraphqlError>,
) -> Result<(), GraphqlError> {
    authorize_plugin_document(document, variables, authorize)
}

#[cfg(test)]
mod plugin_authorization_tests {
    use super::*;
    use async_graphql::Variables;
    use std::cell::Cell;

    fn check(document: &str, variables: Variables) -> Result<(), GraphqlError> {
        check_scopes(document, variables, &["plugin:read", "plugin:run"])
    }

    fn check_scopes(
        document: &str,
        variables: Variables,
        scopes: &[&str],
    ) -> Result<(), GraphqlError> {
        let document = parse_query(document).unwrap();
        fragments::validate(&document)?;
        authorize_plugin_document(&document, &variables, |scope, id| {
            if scopes.contains(&scope) && id == "fixture" {
                Ok(())
            } else {
                Err(GraphqlError::ScopeInsufficient)
            }
        })
    }

    #[test]
    fn authorizes_all_operations_and_fragment_targets_with_defaults() {
        let query = r#"
            query Read($id: String = "fixture") { ...Root }
            mutation Run { runPluginAction(id: "fixture", action: "a", workflow: "noko/a") { accepted } }
            fragment Root on Query { alias: plugin(id: $id) { id } }
        "#;
        assert!(check(query, Variables::default()).is_ok());
        assert!(
            check(
                query,
                Variables::from_json(serde_json::json!({"id": "other"}))
            )
            .is_err()
        );
    }

    #[test]
    fn each_plugin_root_requires_its_own_scope() {
        let read = r#"{ plugin(id: "fixture") { id } }"#;
        let run = r#"mutation { runPluginAction(id: "fixture", action: "a", workflow: "noko/a") { accepted } }"#;
        for (query, allowed, denied) in [
            (read, "plugin:read", "plugin:run"),
            (run, "plugin:run", "plugin:read"),
        ] {
            assert!(check_scopes(query, Variables::default(), &[allowed]).is_ok());
            assert!(check_scopes(query, Variables::default(), &[denied]).is_err());
        }
    }

    #[test]
    fn denies_unselected_owner_and_unresolved_or_other_targets_before_execution() {
        for query in [
            r#"query Good { plugin(id: "fixture") { id } } mutation Bad { disablePlugin(id: "fixture") { accepted } }"#,
            r#"{ __schema { queryType { name } } }"#,
            r#"{ plugin(id: "fixture") { __typename id } }"#,
            r#"query Read { plugin(id: "fixture") { ...Info } } fragment Info on Plugin { alias: __typename }"#,
            r#"query Bad($id: String!) { plugin(id: $id) { id } }"#,
            r#"{ plugin(id: "other") { id } }"#,
            r#"{ plugins { id } }"#,
        ] {
            let effects = Cell::new(0);
            let result = check(query, Variables::default());
            if result.is_ok() {
                effects.set(effects.get() + 1);
            }
            assert!(result.is_err(), "{query}");
            assert_eq!(effects.get(), 0);
        }
    }
}
