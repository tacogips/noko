//! Validated tool kinds supplied by trusted host composition.
use std::collections::BTreeSet;

/// A host-issued set of read-only ACP tool kinds.
#[derive(Clone, Debug)]
pub struct ToolKindGrant(BTreeSet<String>);

impl ToolKindGrant {
    /// Reject tool kinds that can mutate state or are not understood.
    pub fn readonly(kinds: impl IntoIterator<Item = String>) -> Result<Self, &'static str> {
        let kinds: BTreeSet<_> = kinds.into_iter().collect();
        if kinds.is_empty()
            || kinds
                .iter()
                .any(|kind| !matches!(kind.as_str(), "read" | "search" | "execute"))
        {
            return Err("invalid read-only tool grant");
        }
        Ok(Self(kinds))
    }

    pub(super) fn kinds(&self) -> &BTreeSet<String> {
        &self.0
    }
}

#[cfg(test)]
mod tests {
    use super::ToolKindGrant;

    #[test]
    fn rejects_empty_and_mutating_authority() {
        assert!(ToolKindGrant::readonly([]).is_err());
        assert!(ToolKindGrant::readonly(["write".into()]).is_err());
        assert!(ToolKindGrant::readonly(["read".into(), "execute".into()]).is_ok());
    }
}
