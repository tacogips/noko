use crate::{
    Domain, RootField, RootKind, Scope, ScopePolicy, authorization::introspection, root_field,
    root_fields,
};

/// The set of GraphQL domains mounted by a host.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum HostSurfaceProfile {
    ServeMachine,
    ServeBrowser,
    CliLibrary,
    NokoApp,
}

impl HostSurfaceProfile {
    /// Whether the host mounts a given domain.
    #[must_use]
    pub const fn mounts(self, domain: Domain) -> bool {
        use Domain::*;

        match self {
            Self::ServeMachine => !matches!(domain, Console | Configuration),
            Self::ServeBrowser => !matches!(domain, Routine),
            Self::CliLibrary => !matches!(domain, WorkflowExecution | Console | Configuration),
            Self::NokoApp => !matches!(domain, TaskHandover),
        }
    }

    /// Iterate over the host's planned root fields.
    pub fn roots(self) -> impl Iterator<Item = &'static RootField> {
        root_fields()
            .iter()
            .filter(move |field| self.mounts(field.domain))
    }

    /// Look up a root visible on this host.
    #[must_use]
    pub fn root(self, kind: RootKind, name: &str) -> Option<&'static RootField> {
        root_field(kind, name).filter(|field| self.mounts(field.domain))
    }
}

impl ScopePolicy for HostSurfaceProfile {
    fn required_scope(&self, root: RootKind, field: &str) -> Option<Scope> {
        if introspection(field) {
            return Some(Scope::Read);
        }
        self.root(root, field).map(|field| field.scope)
    }
}
