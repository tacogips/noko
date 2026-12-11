#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub mod formal_hooks;

mod resolvers;
pub use resolvers::{MutationError, register_write_resolvers};

mod correlation;
pub use correlation::*;

use noko_plugin_wrike_core::{Definition, Executor, Tier};
use serde_json::Value;

/// Operations available in this tier.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Operation {
    UpdateContact,
    UpdateUser,
    CreateGroup,
    UpdateGroup,
    UpdateAccount,
    CreateSpace,
    UpdateSpace,
    CreateFolder,
    UpdateFolder,
    CopyFolder,
    CreateProject,
    UpdateProject,
    CreateTask,
    UpdateTask,
    CreateComment,
    UpdateComment,
    UploadTaskAttachment,
    UploadFolderAttachment,
    UpdateAttachment,
    CreateTimelog,
    UpdateTimelog,
    CreateCustomField,
    UpdateCustomField,
    CreateWorkflow,
    UpdateWorkflow,
    CreateWebhook,
    UpdateWebhookStatus,
}

impl Operation {
    /// Public GraphQL field and underlying capability identifier.
    pub const fn names(self) -> (&'static str, &'static str) {
        match self {
            Self::UpdateContact => ("updateContact", "contacts.update"),
            Self::UpdateUser => ("updateUser", "users.update"),
            Self::CreateGroup => ("createGroup", "groups.create"),
            Self::UpdateGroup => ("updateGroup", "groups.update"),
            Self::UpdateAccount => ("updateAccount", "account.update"),
            Self::CreateSpace => ("createSpace", "spaces.create"),
            Self::UpdateSpace => ("updateSpace", "spaces.update"),
            Self::CreateFolder => ("createFolder", "folders.create"),
            Self::UpdateFolder => ("updateFolder", "folders.update"),
            Self::CopyFolder => ("copyFolder", "folders.copy"),
            Self::CreateProject => ("createProject", "projects.create"),
            Self::UpdateProject => ("updateProject", "projects.update"),
            Self::CreateTask => ("createTask", "tasks.create"),
            Self::UpdateTask => ("updateTask", "tasks.update"),
            Self::CreateComment => ("createComment", "comments.create"),
            Self::UpdateComment => ("updateComment", "comments.update"),
            Self::UploadTaskAttachment => ("uploadTaskAttachment", "attachments.upload.task"),
            Self::UploadFolderAttachment => ("uploadFolderAttachment", "attachments.upload.folder"),
            Self::UpdateAttachment => ("updateAttachment", "attachments.update"),
            Self::CreateTimelog => ("createTimelog", "timelogs.create"),
            Self::UpdateTimelog => ("updateTimelog", "timelogs.update"),
            Self::CreateCustomField => ("createCustomField", "customFields.create"),
            Self::UpdateCustomField => ("updateCustomField", "customFields.update"),
            Self::CreateWorkflow => ("createWorkflow", "workflows.create"),
            Self::UpdateWorkflow => ("updateWorkflow", "workflows.update"),
            Self::CreateWebhook => ("createWebhook", "webhooks.create"),
            Self::UpdateWebhookStatus => ("updateWebhookStatus", "webhooks.update"),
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
        Operation::UpdateContact,
        Operation::UpdateUser,
        Operation::CreateGroup,
        Operation::UpdateGroup,
        Operation::UpdateAccount,
        Operation::CreateSpace,
        Operation::UpdateSpace,
        Operation::CreateFolder,
        Operation::UpdateFolder,
        Operation::CopyFolder,
        Operation::CreateProject,
        Operation::UpdateProject,
        Operation::CreateTask,
        Operation::UpdateTask,
        Operation::CreateComment,
        Operation::UpdateComment,
        Operation::UploadTaskAttachment,
        Operation::UploadFolderAttachment,
        Operation::UpdateAttachment,
        Operation::CreateTimelog,
        Operation::UpdateTimelog,
        Operation::CreateCustomField,
        Operation::UpdateCustomField,
        Operation::CreateWorkflow,
        Operation::UpdateWorkflow,
        Operation::CreateWebhook,
        Operation::UpdateWebhookStatus,
    ];
    OPERATIONS
        .iter()
        .map(|operation| Definition {
            name: operation.names().0,
            tier: Tier::Writer,
        })
        .collect()
}

/// Tier-scoped typed client backed by a shared executor.
pub struct Client<E> {
    executor: E,
}

impl<E: Executor> Client<E> {
    pub fn new(executor: E) -> Self {
        Self { executor }
    }

    /// Create a task using the specialist-compatible input shape.
    pub fn create_task(
        &self,
        folder_id: &str,
        title: &str,
        description: &str,
    ) -> Result<Value, E::Error> {
        self.execute(Operation::CreateTask, serde_json::json!({"input": {"folderId": folder_id, "title": title, "description": description}}))
    }

    /// Update a task while preserving the supplied correlation description.
    pub fn update_task(
        &self,
        task_id: &str,
        status: &str,
        description: &str,
    ) -> Result<Value, E::Error> {
        self.execute(Operation::UpdateTask, serde_json::json!({"input": {"taskId": task_id, "status": status, "description": description}}))
    }

    /// Execute an operation authorized by this client's tier.
    pub fn execute(&self, operation: Operation, arguments: Value) -> Result<Value, E::Error> {
        self.executor.execute(operation.names().1, arguments)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn catalog_matches_metadata() {
        let definitions = definitions();
        let metadata = metadata().expect("valid embedded catalog");
        assert_eq!(definitions.len(), 27);
        assert_eq!(definitions.len(), metadata.len());
        for (definition, item) in definitions.iter().zip(metadata) {
            assert_eq!(item["field"].as_str(), Some(definition.name));
            assert_eq!(definition.tier, Tier::Writer);
        }
    }
}
