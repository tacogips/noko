use thiserror::Error;

/// Errors produced while compiling or running a pattern.
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum RegexError {
    /// The pattern is not valid for the supported engine.
    #[error("invalid pattern {pattern:?}: {message}")]
    Syntax { pattern: String, message: String },
    /// The pattern uses an ICU construct with different semantics.
    #[error("unsupported ICU construct in {pattern:?}: {detail}")]
    UnsupportedIcuConstruct { pattern: String, detail: String },
    /// The bounded backtracking engine exhausted its limit.
    #[error("regex backtracking limit exceeded")]
    BacktrackLimitExceeded,
}
