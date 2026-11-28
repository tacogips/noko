//! Ordered transport stages and conservative write retry outcomes.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Stage {
    #[default]
    None,
    Dns,
    Connect,
    Tls,
    RequestWriting,
    RequestWritten,
    Response,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    NotDispatched,
    Rejected,
    Unknown,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WriteRetryDecision {
    Retry,
    Stop,
    Unknown,
}
