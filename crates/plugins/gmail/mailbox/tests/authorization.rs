#![forbid(unsafe_code)]

use noko_plugin_gmail_core::{GmailMode, GmailOpKind, mode_allows};

#[test]
fn mailbox_mutations_are_limited_to_threads_tier() {
    assert!(mode_allows(
        GmailMode::Threads,
        GmailOpKind::MailboxMutation
    ));
    for mode in [
        GmailMode::Reader,
        GmailMode::Draft,
        GmailMode::Sender,
        GmailMode::MessageBox,
    ] {
        assert!(!mode_allows(mode, GmailOpKind::MailboxMutation));
    }
}
