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

pub(crate) const GENERATORS: &[super::Generator] = &[
    analytics_apis::GENERATOR,
    calendar_docs_apis::GENERATOR,
    docs_calendar_mutate::GENERATOR,
    gmail_mailbox::GENERATOR,
    gmail_messages::GENERATOR,
    gmail_tier::GENERATOR,
    google_o_auth_scope::GENERATOR,
    marketing_ops::GENERATOR,
    marketing_service_policy::GENERATOR,
    service_ops::GENERATOR,
    notion_ops::GENERATOR,
    notion_tier::GENERATOR,
    ocr_youtube_policy::GENERATOR,
    ocr_ops::GENERATOR,
    wrike_ops::GENERATOR,
    wrike_tier::GENERATOR,
    youtube_ops::GENERATOR,
];
