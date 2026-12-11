//! Transport-authenticated execution principal.
use super::ExecutionRejection;
use crate::{Scope, registry::RegistryPrincipal};
use noko_adapter::workflow_plugin::{AuthenticatedOwner, MintKey};

/// Transport-authenticated identity, never decoded from GraphQL input.
#[derive(Clone)]
pub struct ExecutionPrincipal {
    id: String,
    locally_trusted: bool,
    scope: Scope,
}
impl ExecutionPrincipal {
    pub(crate) fn from_registry(principal: &RegistryPrincipal, scope: Scope) -> Self {
        Self {
            id: principal.id.clone(),
            locally_trusted: principal.locally_trusted,
            scope,
        }
    }

    /// Construct the owner for the in-process CLI composition root only.
    pub fn local_host_owner() -> Self {
        Self {
            id: noko_workflow::LOCAL_OWNER.into(),
            locally_trusted: true,
            scope: Scope::Admin,
        }
    }

    /// Construct an in-process serve authority scoped to a persisted owner.
    /// Callers must first verify that serve is authorized to manage the session.
    pub fn serve_system_owner(owner: &str) -> Self {
        Self {
            id: owner.to_owned(),
            locally_trusted: true,
            scope: Scope::Admin,
        }
    }

    /// Construct a principal for tests.
    #[cfg(any(test, feature = "test-support"))]
    pub fn for_test(id: &str, scope: Scope, locally_trusted: bool) -> Self {
        Self {
            id: id.into(),
            scope,
            locally_trusted,
        }
    }

    /// Return the authenticated identity.
    pub fn id(&self) -> &str {
        &self.id
    }

    /// Return the authorized scope.
    pub fn scope(&self) -> Scope {
        self.scope
    }

    /// Return whether the principal is locally trusted.
    pub fn locally_trusted(&self) -> bool {
        self.locally_trusted
    }

    /// Mint the validated owner associated with this principal.
    pub fn owner(&self) -> Result<AuthenticatedOwner, ExecutionRejection> {
        AuthenticatedOwner::__mint(self.id.clone(), MintKey::__new()).map_err(|_| {
            ExecutionRejection {
                code: "INVALID_EXECUTION".into(),
                message: "Owner identity is required".into(),
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn principal_owner_mints_nonempty() {
        let principal = ExecutionPrincipal {
            id: "owner".into(),
            locally_trusted: false,
            scope: Scope::Read,
        };
        assert_eq!(principal.owner().unwrap().as_str(), "owner");
    }
}
