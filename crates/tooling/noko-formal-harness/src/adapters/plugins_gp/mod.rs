pub mod analytics_apis;
pub mod calendar_docs_apis;
pub mod docs_calendar_mutate;
pub mod gmail_mailbox;
pub mod gmail_messages;
pub mod gmail_tier;
pub mod google_o_auth_scope;
pub mod marketing_ops;
pub mod marketing_service_policy;
pub mod notion_ops;
pub mod notion_tier;
pub mod ocr_ops;
pub mod ocr_youtube_policy;
pub mod service_ops;
pub mod wrike_ops;
pub mod wrike_tier;
pub mod youtube_ops;

pub fn entries() -> Vec<crate::adapter::AdapterEntry> {
    let mut entries = Vec::new();
    entries.extend_from_slice(analytics_apis::ENTRIES);
    entries.extend_from_slice(calendar_docs_apis::ENTRIES);
    entries.extend_from_slice(docs_calendar_mutate::ENTRIES);
    entries.extend_from_slice(gmail_mailbox::ENTRIES);
    entries.extend_from_slice(gmail_messages::ENTRIES);
    entries.extend_from_slice(gmail_tier::ENTRIES);
    entries.extend_from_slice(google_o_auth_scope::ENTRIES);
    entries.extend_from_slice(marketing_ops::ENTRIES);
    entries.extend_from_slice(marketing_service_policy::ENTRIES);
    entries.extend_from_slice(service_ops::ENTRIES);
    entries.extend_from_slice(notion_ops::ENTRIES);
    entries.extend_from_slice(notion_tier::ENTRIES);
    entries.extend_from_slice(ocr_youtube_policy::ENTRIES);
    entries.extend_from_slice(ocr_ops::ENTRIES);
    entries.extend_from_slice(wrike_ops::ENTRIES);
    entries.extend_from_slice(wrike_tier::ENTRIES);
    entries.extend_from_slice(youtube_ops::ENTRIES);
    entries
}
