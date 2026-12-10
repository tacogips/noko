#![forbid(unsafe_code)]
//! Apple Mail snapshot and automation helpers.

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

mod mime;
mod read;
pub use mime::{MimePart, parse_emlx, parse_mime};
pub use read::{MailAccount, MailMessage, MailMessageDetail, MailReader, Mailbox, MessagePage};

use noko_plugin_apple_config::AppleConfig;
use noko_plugin_apple_core::{AppleError, ErrorCode};
use noko_plugin_apple_filestore::{CacheStore, snapshot_sqlite_db};
use noko_plugin_apple_osa::{OsaRunner, classify_osa_error, frame_write_script};
use noko_sqlitex::{Database, OpenMode, SqliteOptions};
use std::path::Path;
use tokio_util::sync::CancellationToken;

fn enabled(config: &AppleConfig) -> Result<(), AppleError> {
    if config.domains.mail {
        Ok(())
    } else {
        Err(AppleError::coded(
            ErrorCode::DomainDisabled,
            "Mail is disabled",
        ))
    }
}

/// Open a private, read-only snapshot of a caller-selected Envelope Index.
pub fn open_snapshot(
    config: &AppleConfig,
    source: &Path,
    cache: &Path,
) -> Result<Database, AppleError> {
    enabled(config)?;
    std::fs::File::open(source).map_err(|error| match error.raw_os_error() {
        Some(libc::EACCES | libc::EPERM) => AppleError::coded(
            ErrorCode::FullDiskAccessRequired,
            "Full disk access is required to read Mail",
        ),
        _ if error.kind() == std::io::ErrorKind::NotFound => {
            AppleError::coded(ErrorCode::MailStoreNotFound, "Mail store was not found")
        }
        _ => AppleError::coded(ErrorCode::StorageError, "Unable to read Mail store"),
    })?;
    let snapshot = snapshot_sqlite_db(source, cache, "mail")?;
    Database::open(
        &snapshot,
        OpenMode::StrictReadOnly,
        &SqliteOptions::read_only_default(),
        CancellationToken::new(),
    )
    .map_err(|_| AppleError::coded(ErrorCode::StorageError, "Unable to open Mail snapshot"))
}

/// A decoded Mail mailbox URL.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MailboxUrl {
    pub scheme: String,
    pub account: String,
    pub path: String,
}
pub struct MailboxUrlParser;
impl MailboxUrlParser {
    pub fn parse(input: &str) -> Result<MailboxUrl, AppleError> {
        let url = url::Url::parse(input).map_err(|_| invalid("Invalid mailbox URL"))?;
        if !matches!(url.scheme(), "imap" | "ews" | "local") {
            return Err(invalid("Unsupported mailbox URL"));
        }
        let (_, remainder) = input
            .split_once("://")
            .ok_or_else(|| invalid("Invalid mailbox URL"))?;
        let (authority, path) = remainder
            .split_once('/')
            .ok_or_else(|| invalid("Invalid mailbox URL"))?;
        if authority.contains(['@', ':', '?', '#'])
            || path.contains(['?', '#'])
            || path
                .split('/')
                .any(|segment| segment.is_empty() || segment == "." || segment == "..")
        {
            return Err(invalid("Invalid mailbox URL"));
        }
        Ok(MailboxUrl {
            scheme: url.scheme().into(),
            account: percent_decode(url.host_str().unwrap_or_default()),
            path: path
                .split('/')
                .map(|segment| {
                    percent_decode(segment)
                        .replace('%', "%25")
                        .replace('/', "%2F")
                })
                .collect::<Vec<_>>()
                .join("/"),
        })
    }
}
fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut decoded = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] == b'%'
            && let Some(digits) = bytes.get(index + 1..index + 3)
            && let Ok(hex) = std::str::from_utf8(digits)
            && let Ok(byte) = u8::from_str_radix(hex, 16)
        {
            decoded.push(byte);
            index += 3;
        } else {
            decoded.push(bytes[index]);
            index += 1;
        }
    }
    String::from_utf8_lossy(&decoded).into_owned()
}
fn invalid(message: &str) -> AppleError {
    AppleError::coded(ErrorCode::InvalidArgument, message)
}

/// Stable SHA-256 identifier of the provided bytes.
#[must_use]
pub fn stable_id(data: &[u8]) -> String {
    ring::digest::digest(&ring::digest::SHA256, data)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}
/// Write an attachment under its digest and return its cache key.
pub fn materialize_attachment(
    config: &AppleConfig,
    cache: &CacheStore,
    data: &[u8],
) -> Result<String, AppleError> {
    enabled(config)?;
    if data.len() as u64 > config.limits.max_attachment_bytes {
        return Err(AppleError::coded(
            ErrorCode::FileTooLarge,
            "Attachment exceeds the configured limit",
        ));
    }
    let id = stable_id(data);
    cache.write(&id, data)?;
    Ok(id)
}

/// Supported Mail mutations.
#[derive(Debug, Clone, Copy)]
pub enum MailWrite<'a> {
    SetRead(bool),
    SetFlagged(bool),
    Move(&'a MailboxUrl),
    Delete,
}
/// Execute a single framed Mail mutation with conservative retry semantics.
pub async fn write<R: OsaRunner + ?Sized>(
    config: &AppleConfig,
    runner: &R,
    source: &MailboxUrl,
    id: &str,
    action: MailWrite<'_>,
) -> Result<String, AppleError> {
    enabled(config)?;
    let id = serde_json::to_string(id).map_err(|_| invalid("Invalid message identifier"))?;
    let source = mailbox_specifier(source)?;
    let (destination, operation) = match action {
        MailWrite::SetRead(value) => (String::new(), format!("message.readStatus = {value};")),
        MailWrite::SetFlagged(value) => {
            (String::new(), format!("message.flaggedStatus = {value};"))
        }
        MailWrite::Move(destination) => (
            format!("const destination = {};", mailbox_specifier(destination)?),
            "app.move(message, {to: destination});".to_string(),
        ),
        MailWrite::Delete => (String::new(), "app.delete(message);".to_string()),
    };
    let script = frame_write_script(&format!(
        "const app = Application('Mail'); const message = {source}.messages.byId({id}); {destination} appleGatewayWillWrite(); {operation}"
    ));
    noko_plugin_apple_writeretry::execute_write_with_retry(&config.write_retry, || async {
        runner
            .run_with_evidence(&script)
            .await
            .map(|result| result.stdout)
            .map_err(|error| {
                let (failure, code) = classify_osa_error(&error, false);
                (AppleError::coded(code, "Mail automation failed"), failure)
            })
    })
    .await
    .map_err(|(error, _)| error)
}

fn mailbox_specifier(mailbox: &MailboxUrl) -> Result<String, AppleError> {
    let mut specifier = match mailbox.scheme.as_str() {
        "local" => "app".to_string(),
        "imap" | "ews" => {
            let account = serde_json::to_string(&mailbox.account)
                .map_err(|_| invalid("Invalid mailbox account"))?;
            format!("app.accounts.byId({account})")
        }
        _ => return Err(invalid("Unsupported mailbox URL")),
    };
    for segment in mailbox.path.split('/') {
        let segment = serde_json::to_string(&percent_decode(segment))
            .map_err(|_| invalid("Invalid mailbox"))?;
        specifier.push_str(&format!(".mailboxes.byName({segment})"));
    }
    Ok(specifier)
}
