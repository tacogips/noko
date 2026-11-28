#![forbid(unsafe_code)]

use noko_plugin_wrike_core::{Definition, Executor, Tier};
use serde_json::Value;

/// Operations available in this tier.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Operation {
    Contacts,
    Contact,
    ContactsHistory,
    User,
    UserTypes,
    Groups,
    Group,
    Account,
    AccessRoles,
    Spaces,
    Space,
    Folders,
    Folder,
    FoldersHistory,
    Projects,
    Project,
    Tasks,
    Task,
    TasksHistory,
    Comments,
    Comment,
    Attachments,
    Attachment,
    AttachmentDownloadUrl,
    AttachmentDownload,
    AttachmentPreview,
    Timelogs,
    Timelog,
    CustomFields,
    CustomField,
    Workflows,
    Webhooks,
    Webhook,
}

impl Operation {
    /// Public GraphQL field and underlying capability identifier.
    pub const fn names(self) -> (&'static str, &'static str) {
        match self {
            Self::Contacts => ("contacts", "contacts.list"),
            Self::Contact => ("contact", "contacts.get"),
            Self::ContactsHistory => ("contactsHistory", "contacts.history"),
            Self::User => ("user", "users.get"),
            Self::UserTypes => ("userTypes", "users.types.list"),
            Self::Groups => ("groups", "groups.list"),
            Self::Group => ("group", "groups.get"),
            Self::Account => ("account", "account.get"),
            Self::AccessRoles => ("accessRoles", "accessRoles.list"),
            Self::Spaces => ("spaces", "spaces.list"),
            Self::Space => ("space", "spaces.get"),
            Self::Folders => ("folders", "folders.list"),
            Self::Folder => ("folder", "folders.get"),
            Self::FoldersHistory => ("foldersHistory", "folders.history"),
            Self::Projects => ("projects", "projects.list"),
            Self::Project => ("project", "projects.get"),
            Self::Tasks => ("tasks", "tasks.list"),
            Self::Task => ("task", "tasks.get"),
            Self::TasksHistory => ("tasksHistory", "tasks.history"),
            Self::Comments => ("comments", "comments.list"),
            Self::Comment => ("comment", "comments.get"),
            Self::Attachments => ("attachments", "attachments.list"),
            Self::Attachment => ("attachment", "attachments.get"),
            Self::AttachmentDownloadUrl => ("attachmentDownloadUrl", "attachments.url"),
            Self::AttachmentDownload => ("attachmentDownload", "attachments.download"),
            Self::AttachmentPreview => ("attachmentPreview", "attachments.preview"),
            Self::Timelogs => ("timelogs", "timelogs.list"),
            Self::Timelog => ("timelog", "timelogs.get"),
            Self::CustomFields => ("customFields", "customFields.list"),
            Self::CustomField => ("customField", "customFields.get"),
            Self::Workflows => ("workflows", "workflows.list"),
            Self::Webhooks => ("webhooks", "webhooks.list"),
            Self::Webhook => ("webhook", "webhooks.get"),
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
        Operation::Contacts,
        Operation::Contact,
        Operation::ContactsHistory,
        Operation::User,
        Operation::UserTypes,
        Operation::Groups,
        Operation::Group,
        Operation::Account,
        Operation::AccessRoles,
        Operation::Spaces,
        Operation::Space,
        Operation::Folders,
        Operation::Folder,
        Operation::FoldersHistory,
        Operation::Projects,
        Operation::Project,
        Operation::Tasks,
        Operation::Task,
        Operation::TasksHistory,
        Operation::Comments,
        Operation::Comment,
        Operation::Attachments,
        Operation::Attachment,
        Operation::AttachmentDownloadUrl,
        Operation::AttachmentDownload,
        Operation::AttachmentPreview,
        Operation::Timelogs,
        Operation::Timelog,
        Operation::CustomFields,
        Operation::CustomField,
        Operation::Workflows,
        Operation::Webhooks,
        Operation::Webhook,
    ];
    OPERATIONS
        .iter()
        .map(|operation| Definition {
            name: operation.names().0,
            tier: Tier::Reader,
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

    /// Read one bounded page of tasks for specialist reconciliation.
    pub fn tasks(&self, folder_id: &str, cursor: Option<&str>) -> Result<Value, E::Error> {
        self.execute(Operation::Tasks, serde_json::json!({"scope": {"folderId": folder_id}, "page": {"pageSize": 100, "nextPageToken": cursor}}))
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
        assert_eq!(definitions.len(), 33);
        assert_eq!(definitions.len(), metadata.len());
        for (definition, item) in definitions.iter().zip(metadata) {
            assert_eq!(item["field"].as_str(), Some(definition.name));
            assert_eq!(definition.tier, Tier::Reader);
        }
    }
}
