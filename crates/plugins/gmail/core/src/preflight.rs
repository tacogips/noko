//! Credential-free validation and authorization before an auth bootstrap.
//!
//! The caller must supply the complete Gmail catalog, operation policy, and
//! conservative hydration estimator. This module does not bootstrap credentials.
use std::collections::BTreeMap;

use noko_tool_kit::{
    catalog::{Catalog, OperationKind},
    graphql::{GraphqlError, ast::Document, parser, validator},
};
use serde_json::{Map, Value};

use crate::{GmailMode, GmailOpKind, mode_allows};

/// A validated snapshot that can be passed to the execution phase.
#[derive(Debug, Clone)]
pub struct PreparedGraphql {
    document: Document,
    variables: Map<String, Value>,
    estimated_requests: usize,
}

impl PreparedGraphql {
    #[must_use]
    pub const fn document(&self) -> &Document {
        &self.document
    }

    #[must_use]
    pub const fn variables(&self) -> &Map<String, Value> {
        &self.variables
    }

    #[must_use]
    pub const fn estimated_requests(&self) -> usize {
        self.estimated_requests
    }
}

/// Root operation names and their required tier, keyed by operation kind.
pub type RootPolicy = BTreeMap<(OperationKind, String), GmailOpKind>;

/// Parse and validate before tier authorization, then check hydration cost.
///
/// `catalog` and `policy` must cover all Gmail root fields, including fields
/// unavailable to this executable. Missing policy entries fail closed. The
/// estimator must account conservatively for all possible provider requests.
pub fn prepare<F>(
    source: &str,
    variables: Map<String, Value>,
    catalog: &Catalog,
    policy: &RootPolicy,
    mode: GmailMode,
    estimate: F,
) -> Result<PreparedGraphql, GraphqlError>
where
    F: FnOnce(&Document, &Map<String, Value>) -> Result<usize, GraphqlError>,
{
    let document = parser::parse(source)?;
    validator::validate(&document, &variables, catalog)?;
    for field in &document.fields {
        let kind = policy
            .get(&(document.kind, field.name.clone()))
            .ok_or_else(|| GraphqlError::new("VALIDATION", "root operation has no policy"))?;
        if !mode_allows(mode, *kind) {
            return Err(GraphqlError::new(
                "CAPABILITY_DENIED",
                "operation is not permitted",
            ));
        }
    }
    let estimated_requests = estimate(&document, &variables)?;
    if estimated_requests > 1_000 {
        return Err(GraphqlError::new(
            "RESOURCE_LIMIT",
            "request budget exceeded",
        ));
    }
    Ok(PreparedGraphql {
        document,
        variables,
        estimated_requests,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_tool_kit::catalog::{Operation, TypeRef};
    use std::cell::Cell;

    fn fixtures() -> (Catalog, RootPolicy) {
        let mut policy = RootPolicy::new();
        policy.insert(
            (OperationKind::Query, "profile".into()),
            GmailOpKind::ReadQuery,
        );
        policy.insert(
            (OperationKind::Mutation, "sendMessage".into()),
            GmailOpKind::SendMutation,
        );
        let operations = [
            ("profile", OperationKind::Query),
            ("sendMessage", OperationKind::Mutation),
        ]
        .into_iter()
        .map(|(name, kind)| Operation {
            name: name.into(),
            kind,
            description: None,
            args: vec![],
            result_type: Some(TypeRef::Named("String".into())),
        })
        .collect();
        (
            Catalog {
                provider: "gmail".into(),
                tier: "full".into(),
                types: vec![],
                operations,
            },
            policy,
        )
    }

    #[test]
    fn validation_and_authorization_precede_budget() {
        let (catalog, policy) = fixtures();
        let called = Cell::new(false);
        let error = prepare(
            "mutation { sendMessage }",
            Map::new(),
            &catalog,
            &policy,
            GmailMode::Reader,
            |_, _| {
                called.set(true);
                Ok(1_001)
            },
        )
        .unwrap_err();
        assert_eq!(error.code, "CAPABILITY_DENIED");
        assert!(!called.get());
        let error = prepare(
            "query { missing }",
            Map::new(),
            &catalog,
            &policy,
            GmailMode::Reader,
            |_, _| {
                called.set(true);
                Ok(1_001)
            },
        )
        .unwrap_err();
        assert_ne!(error.code, "CAPABILITY_DENIED");
        assert!(!called.get());
        let error = prepare(
            "{ profile }",
            Map::new(),
            &catalog,
            &policy,
            GmailMode::Reader,
            |_, _| Ok(1_001),
        )
        .unwrap_err();
        assert_eq!(error.code, "RESOURCE_LIMIT");
    }

    #[test]
    fn prepared_request_owns_its_inputs_and_unknown_policy_denies() {
        let (catalog, mut policy) = fixtures();
        let mut variables = Map::new();
        variables.insert("unused".into(), Value::Bool(true));
        // A valid request without variables retains its parsed snapshot.
        let prepared = prepare(
            "{ profile }",
            Map::new(),
            &catalog,
            &policy,
            GmailMode::Reader,
            |_, _| Ok(1),
        )
        .unwrap();
        assert_eq!(prepared.document().fields[0].name, "profile");
        assert_eq!(prepared.estimated_requests(), 1);
        policy.clear();
        let error = prepare(
            "{ profile }",
            Map::new(),
            &catalog,
            &policy,
            GmailMode::Reader,
            |_, _| Ok(0),
        )
        .unwrap_err();
        assert_eq!(error.code, "VALIDATION");
        variables.clear();
    }
}
