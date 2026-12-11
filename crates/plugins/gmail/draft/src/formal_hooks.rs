//! Feature-gated access to private draft helpers.

use super::GmailCallError;
use noko_plugin_gmail_outbound::OutboundMail;
use serde_json::Value;

/// Apply reply metadata using the production implementation.
pub fn apply_reply_metadata<'a>(
    original: &'a Value,
    mail: &mut OutboundMail,
) -> Result<&'a str, GmailCallError> {
    super::apply_reply_metadata(original, mail)
}

/// Split a raw message using the production implementation.
pub fn split_message(raw: &[u8]) -> Result<(&str, &[u8]), GmailCallError> {
    super::split_message(raw)
}

/// Add forwarded content using the production implementation.
pub fn add_forward_content(
    mail: &mut OutboundMail,
    raw: &[u8],
    mode: super::ForwardMode,
) -> Result<(), GmailCallError> {
    super::add_forward_content(mail, raw, mode)
}
