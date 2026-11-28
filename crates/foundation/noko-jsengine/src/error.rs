/// Errors returned by a JavaScript filter evaluation.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum JsError {
    #[error("JavaScript syntax error: {0}")]
    Syntax(String),
    #[error("JavaScript exception: {0}")]
    Exception(String),
    #[error("filter returned non-boolean value: {got}")]
    NonBoolean { got: String },
    #[error("filter evaluation interrupted")]
    Interrupted,
    #[error("expression exceeds byte limit")]
    ExpressionTooLarge,
    #[error("variables exceed byte limit")]
    VariablesTooLarge,
    #[error("unsupported variable value: {0}")]
    UnsupportedValue(String),
}
