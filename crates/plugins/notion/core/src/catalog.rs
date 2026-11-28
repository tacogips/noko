//! Names-only catalog and tier authorization.
use crate::NotionRole;

pub const QUERIES: [&str; 10] = [
    "downloadBlockFile",
    "fileUpload",
    "downloadBlockImage",
    "page",
    "searchPages",
    "pageProperty",
    "block",
    "blockChildren",
    "pageMarkdown",
    "findChildPage",
];
pub const MUTATIONS: [&str; 13] = [
    "createAttachmentUpload",
    "sendAttachmentUpload",
    "createFileUpload",
    "sendFileUpload",
    "createPage",
    "ensurePagePath",
    "updatePage",
    "archivePage",
    "restorePage",
    "appendBlocks",
    "updateBlock",
    "deleteBlock",
    "updateMarkdown",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OperationKind {
    Query,
    Mutation,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Operation {
    pub name: &'static str,
    pub kind: OperationKind,
    pub is_destructive: bool,
}

/// Look up a catalog operation by exact name.
#[must_use]
pub fn operation(name: &str) -> Option<Operation> {
    let (name, kind) = if let Some(name) = QUERIES.iter().find(|candidate| **candidate == name) {
        (*name, OperationKind::Query)
    } else {
        (
            *MUTATIONS.iter().find(|candidate| **candidate == name)?,
            OperationKind::Mutation,
        )
    };
    Some(Operation {
        name,
        kind,
        is_destructive: matches!(name, "archivePage" | "deleteBlock"),
    })
}

/// Apply the compile-time binary's role to an operation before dispatch.
#[must_use]
pub fn allowed(role: NotionRole, name: &str) -> bool {
    operation(name).is_some_and(|op| op.kind == OperationKind::Query || role.allows_mutation())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn catalog_and_tiers_match_policy() {
        assert_eq!(QUERIES.len(), 10);
        assert_eq!(MUTATIONS.len(), 13);
        for name in QUERIES {
            assert!(allowed(NotionRole::Reader, name));
        }
        for name in MUTATIONS {
            assert!(!allowed(NotionRole::Reader, name));
            assert!(allowed(NotionRole::Writer, name));
            assert_eq!(
                operation(name).unwrap().is_destructive,
                matches!(name, "archivePage" | "deleteBlock")
            );
        }
        for name in ["publishPage", "uploadLocalFile", "unknown"] {
            assert!(!allowed(NotionRole::Reader, name));
        }
    }
}
