//! Wrike-specific limits around the SDK GraphQL subset parser.
use noko_tool_kit::graphql::{
    GraphqlError,
    ast::{Document, Field},
    parser,
};

pub const MAX_DOCUMENT_BYTES: usize = 64 * 1024;
pub const MAX_ROOT_FIELDS: usize = 10;
pub const MAX_DEPTH: usize = 8;

/// Parse a single GraphQL operation within the Wrike resource limits.
pub fn parse(source: &str) -> Result<Document, GraphqlError> {
    if source.len() > MAX_DOCUMENT_BYTES {
        return Err(GraphqlError::syntax("document exceeds 64 KiB"));
    }
    let document = parser::parse(source)?;
    if document.fields.len() > MAX_ROOT_FIELDS {
        return Err(GraphqlError::syntax("too many root fields"));
    }
    fn depth(fields: &[Field], current: usize) -> bool {
        current <= MAX_DEPTH
            && fields
                .iter()
                .all(|field| field.selection.is_empty() || depth(&field.selection, current + 1))
    }
    if !depth(&document.fields, 1) {
        return Err(GraphqlError::syntax("selection depth exceeds eight"));
    }
    Ok(document)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn enforces_wrike_limits() {
        assert!(parse("{ a b c d e f g h i j }").is_ok());
        assert!(parse("{ a b c d e f g h i j k }").is_err());
        assert!(parse("{ a { b { c { d { e { f { g { h } } } } } } } }").is_ok());
        assert!(parse("{ a { b { c { d { e { f { g { h { i } } } } } } } } }").is_err());
        assert!(parse(&" ".repeat(MAX_DOCUMENT_BYTES + 1)).is_err());
    }
}
