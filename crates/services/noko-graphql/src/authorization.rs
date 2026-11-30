use crate::{RootKind, root_field};

/// A principal's scope in increasing order of authority.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
#[repr(u8)]
pub enum Scope {
    Read,
    Operate,
    Admin,
}

impl Scope {
    /// Whether this scope satisfies the required scope.
    #[must_use]
    pub const fn allows(self, required: Self) -> bool {
        self as u8 >= required as u8
    }
}

/// A fail-closed mapping from operation kind and root name to required scope.
pub trait ScopePolicy: Send + Sync {
    fn required_scope(&self, root: RootKind, field: &str) -> Option<Scope>;
}

/// The canonical policy for the complete inventory.
#[derive(Debug, Clone, Copy, Default)]
pub struct AllRootScopePolicy;

impl ScopePolicy for AllRootScopePolicy {
    fn required_scope(&self, root: RootKind, field: &str) -> Option<Scope> {
        required_scope(root, field)
    }
}

/// Classify a full-inventory root or standard introspection by its required scope.
///
/// Structural GraphQL validation still applies to introspection fields.
#[must_use]
pub fn required_scope(root: RootKind, field: &str) -> Option<Scope> {
    if introspection(field) {
        return Some(Scope::Read);
    }
    root_field(root, field).map(|field| field.scope)
}

pub(crate) fn introspection(field: &str) -> bool {
    matches!(field, "__schema" | "__type" | "__typename")
}

/// The principal lacks the scope required by at least one requested root.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
#[error("scope_insufficient")]
pub struct RootAuthorizationError;

/// Authorize the resolved schema roots of every operation in a document.
///
/// Supply original field names after resolving root-level fragments. Operation
/// selection does not restrict this check. Unknown and unmounted roots are
/// denied by the corresponding policies.
pub fn authorize_roots<'a>(
    roots: impl IntoIterator<Item = (RootKind, &'a str)>,
    granted: Scope,
    policy: &dyn ScopePolicy,
) -> Result<(), RootAuthorizationError> {
    for (kind, field) in roots {
        if !policy
            .required_scope(kind, field)
            .is_some_and(|scope| granted.allows(scope))
        {
            return Err(RootAuthorizationError);
        }
    }
    Ok(())
}
