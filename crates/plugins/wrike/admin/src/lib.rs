#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub mod formal_hooks;

mod resolvers;
pub use resolvers::{MutationError, register_admin_resolvers};

mod confirmation;
pub use confirmation::*;

use noko_plugin_wrike_core::{Definition, Executor, Tier};
use serde_json::Value;

/// Operations available in this tier.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Operation {
    DeleteGroup,
    DeleteSpace,
    DeleteFolder,
    DeleteProject,
    DeleteTask,
    DeleteComment,
    DeleteAttachment,
    DeleteTimelog,
    DeleteWebhook,
}

impl Operation {
    /// Selects the reviewed confirmation rule for this delete operation.
    pub const fn confirmation(self) -> DeletionConfirmation {
        match self {
            Self::DeleteComment | Self::DeleteAttachment => {
                DeletionConfirmation::ValidatedRequestIdentifierOnEmptyData
            }
            _ => DeletionConfirmation::ResponseIdentifier,
        }
    }

    /// The single identifier field required by this deletion.
    pub const fn identifier_field(self) -> &'static str {
        match self {
            Self::DeleteGroup => "groupId",
            Self::DeleteSpace => "spaceId",
            Self::DeleteFolder => "folderId",
            Self::DeleteProject => "projectId",
            Self::DeleteTask => "taskId",
            Self::DeleteComment => "commentId",
            Self::DeleteAttachment => "attachmentId",
            Self::DeleteTimelog => "timelogId",
            Self::DeleteWebhook => "webhookId",
        }
    }

    /// Public GraphQL field and underlying capability identifier.
    pub const fn names(self) -> (&'static str, &'static str) {
        match self {
            Self::DeleteGroup => ("deleteGroup", "groups.delete"),
            Self::DeleteSpace => ("deleteSpace", "spaces.delete"),
            Self::DeleteFolder => ("deleteFolder", "folders.delete"),
            Self::DeleteProject => ("deleteProject", "projects.delete"),
            Self::DeleteTask => ("deleteTask", "tasks.delete"),
            Self::DeleteComment => ("deleteComment", "comments.delete"),
            Self::DeleteAttachment => ("deleteAttachment", "attachments.delete"),
            Self::DeleteTimelog => ("deleteTimelog", "timelogs.delete"),
            Self::DeleteWebhook => ("deleteWebhook", "webhooks.delete"),
        }
    }
}

/// Full capability metadata, including argument and result schemas.
pub fn metadata() -> Result<Vec<Value>, serde_json::Error> {
    serde_json::from_str(include_str!("definitions.json"))
}

/// Definitions for registration with the shared core registry.
pub fn definitions() -> Vec<Definition> {
    const OPERATIONS: &[Operation] = &[
        Operation::DeleteGroup,
        Operation::DeleteSpace,
        Operation::DeleteFolder,
        Operation::DeleteProject,
        Operation::DeleteTask,
        Operation::DeleteComment,
        Operation::DeleteAttachment,
        Operation::DeleteTimelog,
        Operation::DeleteWebhook,
    ];
    OPERATIONS
        .iter()
        .map(|operation| Definition {
            name: operation.names().0,
            tier: Tier::Admin,
        })
        .collect()
}

/// A failed deletion, preserving transport errors and uncertain outcomes.
#[derive(Debug, PartialEq, Eq)]
pub enum DeleteError<E> {
    InvalidIdentifier,
    Executor(E),
    OutcomeUnknown,
}

/// Tier-scoped typed client backed by a shared executor.
pub struct Client<E> {
    executor: E,
}

impl<E: Executor> Client<E> {
    pub fn new(executor: E) -> Self {
        Self { executor }
    }

    /// Execute a delete and require evidence of the deleted identifier.
    pub fn execute(
        &self,
        operation: Operation,
        arguments: Value,
    ) -> Result<Value, DeleteError<E::Error>> {
        let identifier = arguments
            .get("input")
            .and_then(|input| input.get(operation.identifier_field()))
            .and_then(Value::as_str)
            .filter(|id| {
                !id.is_empty()
                    && id.len() <= 256
                    && id
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
            })
            .ok_or(DeleteError::InvalidIdentifier)?
            .to_owned();
        let response = self
            .executor
            .execute(operation.names().1, arguments)
            .map_err(DeleteError::Executor)?;
        let data = response
            .get("data")
            .and_then(Value::as_array)
            .ok_or(DeleteError::OutcomeUnknown)?;
        let confirmed = confirmed_identifier(operation.confirmation(), data, &identifier)
            .filter(|id| *id == identifier)
            .ok_or(DeleteError::OutcomeUnknown)?;
        Ok(serde_json::json!({"deletedId": confirmed}))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct FakeExecutor(Value);
    impl Executor for FakeExecutor {
        type Error = ();
        fn execute(&self, _: &str, _: Value) -> Result<Value, ()> {
            Ok(self.0.clone())
        }
    }

    #[test]
    fn delete_requires_confirmation_and_valid_identifier() {
        let request = serde_json::json!({"input": {"commentId": "abc"}});
        let empty = Client::new(FakeExecutor(serde_json::json!({"data": []})));
        assert_eq!(
            empty.execute(Operation::DeleteComment, request.clone()),
            Ok(serde_json::json!({"deletedId": "abc"}))
        );
        let missing = Client::new(FakeExecutor(serde_json::json!({})));
        assert_eq!(
            missing.execute(Operation::DeleteComment, request.clone()),
            Err(DeleteError::OutcomeUnknown)
        );
        let mismatch = Client::new(FakeExecutor(serde_json::json!({"data": [{"id": "other"}]})));
        assert_eq!(
            mismatch.execute(Operation::DeleteComment, request),
            Err(DeleteError::OutcomeUnknown)
        );
        assert_eq!(
            empty.execute(
                Operation::DeleteComment,
                serde_json::json!({"input": {"commentId": "../abc"}})
            ),
            Err(DeleteError::InvalidIdentifier)
        );
        assert_eq!(
            empty.execute(
                Operation::DeleteGroup,
                serde_json::json!({"input": {"groupId": "abc"}})
            ),
            Err(DeleteError::OutcomeUnknown)
        );
    }

    #[test]
    fn catalog_matches_metadata() {
        let definitions = definitions();
        let metadata = metadata().expect("valid embedded catalog");
        assert_eq!(definitions.len(), 9);
        assert_eq!(definitions.len(), metadata.len());
        for (definition, item) in definitions.iter().zip(metadata) {
            assert_eq!(item["field"].as_str(), Some(definition.name));
            assert_eq!(definition.tier, Tier::Admin);
        }
    }
}
