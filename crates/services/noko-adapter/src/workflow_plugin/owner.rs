//! Authenticated owner identity supplied by the execution boundary.

/// A validated, authenticated execution owner.
#[derive(Clone, Debug)]
pub struct AuthenticatedOwner {
    id: String,
}

/// Failure to mint an authenticated owner.
#[derive(Debug)]
pub struct OwnerError;

/// Capability used by the authentication boundary to mint an owner.
#[doc(hidden)]
pub struct MintKey(());
impl MintKey {
    /// Construct the mint capability.
    #[doc(hidden)]
    pub fn __new() -> Self {
        Self(())
    }
}
impl AuthenticatedOwner {
    /// Return the owner's identifier.
    pub fn as_str(&self) -> &str {
        &self.id
    }
    /// Mint an owner after transport authentication.
    #[doc(hidden)]
    pub fn __mint(id: String, _: MintKey) -> Result<Self, OwnerError> {
        if id.trim().is_empty() {
            Err(OwnerError)
        } else {
            Ok(Self { id })
        }
    }
    /// Construct a synthetic owner for tests.
    #[cfg(any(test, feature = "test-support"))]
    pub fn for_test(id: &str) -> Self {
        Self::__mint(id.to_owned(), MintKey::__new()).expect("test owner must not be empty")
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn authenticated_owner_rejects_empty() {
        assert!(AuthenticatedOwner::__mint(String::new(), MintKey::__new()).is_err());
        for blank in [" ", "\t\n", "  "] {
            assert!(AuthenticatedOwner::__mint(blank.into(), MintKey::__new()).is_err());
        }
    }
}
