//! Credential-free GraphQL validation.
use noko_tool_kit::{
    catalog::{Catalog, OperationKind},
    graphql::{
        GraphqlError,
        ast::{Document, Field},
        lexer::{Token, lex},
        parser, validator,
    },
};
use serde_json::{Map, Value};

use crate::tiers::{Tier, known_tier};

/// A parsed and validated request whose input cannot change after preparation.
#[derive(Clone, Debug)]
pub struct PreparedGraphql {
    document: Document,
    variables: Map<String, Value>,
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
}

pub(crate) fn selection_depth(fields: &[Field], depth: usize) -> bool {
    depth <= 8
        && fields
            .iter()
            .all(|field| field.selection.is_empty() || selection_depth(&field.selection, depth + 1))
}

/// Parse and validate without accessing credentials or the network.
pub fn prepare(
    source: &str,
    variables: Map<String, Value>,
    catalog: &Catalog,
    tier: Tier,
) -> Result<PreparedGraphql, GraphqlError> {
    if source.len() > 64 * 1024 {
        return Err(GraphqlError::syntax("document is too large"));
    }
    let tokens = lex(source)?;
    let mut nesting = 0_usize;
    for token in tokens {
        match token {
            Token::Punct('(' | '[' | '{') => {
                nesting += 1;
                if nesting > 16 {
                    return Err(GraphqlError::syntax("nesting is too deep"));
                }
            }
            Token::Punct(')' | ']' | '}') => nesting = nesting.saturating_sub(1),
            _ => {}
        }
    }
    let document = parser::parse(source)?;
    let mutation = document.kind == OperationKind::Mutation;
    if document.fields.len() > if mutation { 1 } else { 10 }
        || !selection_depth(&document.fields, 1)
    {
        return Err(GraphqlError::syntax("selection limit exceeded"));
    }
    for field in &document.fields {
        if known_tier(&field.name, mutation).is_some_and(|required| required > tier) {
            return Err(GraphqlError::new(
                "FORBIDDEN",
                "operation requires a higher tier",
            ));
        }
    }
    validator::validate(&document, &variables, catalog)?;
    Ok(PreparedGraphql {
        document,
        variables,
    })
}
