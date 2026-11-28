use thiserror::Error;
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ResourceLimitKind {
    DocumentBytes,
    Tokens,
    Depth,
    Selections,
    RootFields,
    ContainerEntries,
    InputValueNodes,
    ResolverResultNodes,
    ConcurrentQueryResolvers,
}
impl ResourceLimitKind {
    #[must_use]
    pub const fn max_value(self) -> usize {
        match self {
            Self::DocumentBytes => 262_144,
            Self::Tokens => 20_000,
            Self::Depth => 32,
            Self::Selections | Self::ContainerEntries => 1_000,
            Self::RootFields => 64,
            Self::InputValueNodes | Self::ResolverResultNodes => 10_000,
            Self::ConcurrentQueryResolvers => 8,
        }
    }
}
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum KitError {
    #[error("unknown operation '{0}'")]
    UnknownOperation(String),
    #[error("unknown variable '{0}'")]
    UnknownVariable(String),
    #[error("missing required variable '{0}'")]
    MissingRequiredVariable(String),
    #[error("variable type mismatch: {0}")]
    VariableTypeMismatch(String),
    #[error("invalid selection: {0}")]
    InvalidSelectionPath(String),
    #[error("selection is empty")]
    EmptySelection,
    #[error("invalid type reference: {0}")]
    InvalidTypeRef(String),
    #[error("invalid catalog: {0}")]
    InvalidCatalog(String),
    #[error("invalid search pattern: {0}")]
    InvalidSearchPattern(String),
    #[error("operation '{0}' is a command operation and requires argv encoding")]
    CommandRequiresArgv(String),
    #[error("operation '{0}' requires document encoding")]
    OperationRequiresDocument(String),
    #[error("resource limit exceeded: {kind:?} (maximum {max})")]
    ResourceLimit { kind: ResourceLimitKind, max: usize },
}
