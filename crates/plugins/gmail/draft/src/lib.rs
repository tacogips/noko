#![forbid(unsafe_code)]
//! Gmail draft queries, mutations, and GraphQL registration.

/// Access to production helpers for differential verification.
#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

use std::sync::Arc;

use base64::{
    Engine as _,
    engine::general_purpose::{STANDARD, URL_SAFE, URL_SAFE_NO_PAD},
};
use http::Method;
use noko_plugin_gmail_core::context::{GmailCallContext, GmailCallError, GmailPath};
use noko_plugin_gmail_outbound::{Attachment, OutboundMail, forward_subject, reply_headers};
use noko_plugin_gmail_read as _;
use noko_tool_kit::{
    catalog::{ArgDef, Operation, OperationKind, TypeRef},
    graphql::{Resolver, ResolverFuture, ResolverMap, runtime::ResolverError},
};
use serde_json::{Map, Value, json};

/// Validate a Gmail resource identifier before using it as a path segment.
pub fn validate_id(id: &str) -> Result<(), GmailCallError> {
    if id.is_empty()
        || !id
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || c == b'_' || c == b'-')
    {
        return Err(GmailCallError::InvalidArgument);
    }
    Ok(())
}

fn resource_path(collection: &str, id: &str) -> Result<GmailPath, GmailCallError> {
    GmailPath::new(collection)?.segment(id)
}

/// Fetch a page of drafts, passing Gmail's page token through unchanged.
pub async fn drafts(
    ctx: &GmailCallContext,
    first: Option<u32>,
    after: Option<&str>,
    q: Option<&str>,
) -> Result<Value, GmailCallError> {
    let first = first.map(|n| n.to_string());
    let mut query = Vec::new();
    if let Some(value) = first.as_deref() {
        query.push(("maxResults", value));
    }
    if let Some(value) = after {
        query.push(("pageToken", value));
    }
    if let Some(value) = q {
        query.push(("q", value));
    }
    ctx.get_json(&GmailPath::new("drafts")?, &query).await
}

/// Fetch a draft by identifier.
pub async fn draft(
    ctx: &GmailCallContext,
    id: &str,
    format: Option<&str>,
) -> Result<Value, GmailCallError> {
    let path = resource_path("drafts", id)?;
    let query = format
        .map(|value| vec![("format", value)])
        .unwrap_or_default();
    ctx.get_json(&path, &query).await
}

fn message(mail: &OutboundMail, thread_id: Option<&str>) -> Result<Value, GmailCallError> {
    if let Some(id) = thread_id {
        validate_id(id)?;
    }
    let raw = mail
        .to_mime()
        .map_err(|_| GmailCallError::InvalidArgument)?;
    let mut message = json!({"raw": URL_SAFE_NO_PAD.encode(raw)});
    if let Some(id) = thread_id {
        message["threadId"] = json!(id);
    }
    Ok(json!({"message": message}))
}

/// Create a draft after validating and serializing its message.
pub async fn create_draft(
    ctx: &GmailCallContext,
    mail: &OutboundMail,
    thread_id: Option<&str>,
) -> Result<Value, GmailCallError> {
    ctx.mutate_json(
        Method::POST,
        &GmailPath::new("drafts")?,
        Some(message(mail, thread_id)?),
    )
    .await
}

/// Replace an existing draft.
pub async fn update_draft(
    ctx: &GmailCallContext,
    id: &str,
    mail: &OutboundMail,
    thread_id: Option<&str>,
) -> Result<Value, GmailCallError> {
    let path = resource_path("drafts", id)?;
    ctx.mutate_json(Method::PUT, &path, Some(message(mail, thread_id)?))
        .await
}

/// Delete a draft.
pub async fn delete_draft(ctx: &GmailCallContext, id: &str) -> Result<Value, GmailCallError> {
    let path = resource_path("drafts", id)?;
    ctx.mutate_json(Method::DELETE, &path, None).await
}

async fn metadata(ctx: &GmailCallContext, id: &str) -> Result<Value, GmailCallError> {
    let path = resource_path("messages", id)?;
    ctx.get_json(
        &path,
        &[
            ("format", "metadata"),
            ("metadataHeaders", "Message-ID"),
            ("metadataHeaders", "References"),
            ("metadataHeaders", "Subject"),
            ("metadataHeaders", "From"),
            ("metadataHeaders", "To"),
            ("metadataHeaders", "Cc"),
        ],
    )
    .await
}

fn header<'a>(value: &'a Value, name: &str) -> Option<&'a str> {
    value
        .pointer("/payload/headers")?
        .as_array()?
        .iter()
        .find(|entry| {
            entry
                .get("name")
                .and_then(Value::as_str)
                .is_some_and(|v| v.eq_ignore_ascii_case(name))
        })?
        .get("value")?
        .as_str()
}

/// Create a reply draft threaded to the original message.
pub async fn create_reply_draft(
    ctx: &GmailCallContext,
    original_id: &str,
    mut mail: OutboundMail,
) -> Result<Value, GmailCallError> {
    // Validate outgoing content before fetching the original.
    mail.to_mime()
        .map_err(|_| GmailCallError::InvalidArgument)?;
    let original = metadata(ctx, original_id).await?;
    let thread = apply_reply_metadata(&original, &mut mail)?;
    create_draft(ctx, &mail, Some(thread)).await
}

fn apply_reply_metadata<'a>(
    original: &'a Value,
    mail: &mut OutboundMail,
) -> Result<&'a str, GmailCallError> {
    let thread = original
        .get("threadId")
        .and_then(Value::as_str)
        .ok_or(GmailCallError::InvalidArgument)?;
    validate_id(thread)?;
    let id = header(original, "Message-ID").ok_or(GmailCallError::InvalidArgument)?;
    let refs = header(original, "References")
        .unwrap_or("")
        .split_whitespace()
        .map(str::to_owned)
        .collect::<Vec<_>>();
    let (subject, reply, refs) =
        reply_headers(header(original, "Subject").unwrap_or(""), id, &refs)
            .map_err(|_| GmailCallError::InvalidArgument)?;
    mail.subject = subject;
    mail.in_reply_to = Some(reply);
    mail.references = refs;
    Ok(thread)
}

/// How the fetched original is included in a forward.
pub enum ForwardMode {
    Quoted,
    Attachment,
}

/// Create a forward draft from the original message fetched from Gmail.
pub async fn create_forward_draft(
    ctx: &GmailCallContext,
    original_id: &str,
    mut mail: OutboundMail,
    mode: ForwardMode,
) -> Result<Value, GmailCallError> {
    let path = resource_path("messages", original_id)?;
    // Reject an oversized outgoing message before fetching the original.
    mail.to_mime()
        .map_err(|_| GmailCallError::InvalidArgument)?;
    let original = ctx.get_json(&path, &[("format", "raw")]).await?;
    let raw = original
        .get("raw")
        .and_then(Value::as_str)
        .ok_or(GmailCallError::InvalidArgument)?;
    let raw = URL_SAFE_NO_PAD
        .decode(raw)
        .or_else(|_| URL_SAFE.decode(raw))
        .map_err(|_| GmailCallError::InvalidArgument)?;
    add_forward_content(&mut mail, &raw, mode)?;
    // create_draft serializes the completed message and enforces the size cap.
    create_draft(ctx, &mail, None).await
}

fn split_message(raw: &[u8]) -> Result<(&str, &[u8]), GmailCallError> {
    let (pos, len) = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .map(|p| (p, 4))
        .or_else(|| raw.windows(2).position(|w| w == b"\n\n").map(|p| (p, 2)))
        .ok_or(GmailCallError::InvalidArgument)?;
    let headers = std::str::from_utf8(&raw[..pos]).map_err(|_| GmailCallError::InvalidArgument)?;
    Ok((headers, &raw[pos + len..]))
}

fn raw_header(headers: &str, name: &str) -> Option<String> {
    let mut result = None::<String>;
    for line in headers.lines() {
        let line = line.trim_end_matches('\r');
        if line.starts_with([' ', '\t']) {
            if let Some(value) = result.as_mut() {
                value.push(' ');
                value.push_str(line.trim());
            }
        } else {
            if result.is_some() {
                break;
            }
            if let Some((key, value)) = line.split_once(':')
                && key.eq_ignore_ascii_case(name)
            {
                result = Some(value.trim().to_owned());
            }
        }
    }
    result
}

fn text_part(raw: &[u8], depth: usize) -> Result<String, GmailCallError> {
    if depth > 16 {
        return Err(GmailCallError::InvalidArgument);
    }
    let (headers, body) = split_message(raw)?;
    let content_type = raw_header(headers, "Content-Type").unwrap_or_else(|| "text/plain".into());
    let kind = content_type.split(';').next().unwrap_or("").trim();
    if kind.to_ascii_lowercase().starts_with("multipart/") {
        let boundary = content_type
            .split(';')
            .skip(1)
            .find_map(|part| {
                let (key, value) = part.trim().split_once('=')?;
                key.trim()
                    .eq_ignore_ascii_case("boundary")
                    .then(|| value.trim().trim_matches('"'))
            })
            .ok_or(GmailCallError::InvalidArgument)?;
        let text = std::str::from_utf8(body).map_err(|_| GmailCallError::InvalidArgument)?;
        let delimiter = format!("--{boundary}");
        for part in text.split(&delimiter).skip(1) {
            if part.starts_with("--") {
                break;
            }
            let part = part.trim_start_matches(['\r', '\n']);
            if let Ok(text) = text_part(part.as_bytes(), depth + 1) {
                return Ok(text);
            }
        }
        return Err(GmailCallError::InvalidArgument);
    }
    if !kind.eq_ignore_ascii_case("text/plain") {
        return Err(GmailCallError::InvalidArgument);
    }
    let encoding = raw_header(headers, "Content-Transfer-Encoding").unwrap_or_default();
    let decoded = if encoding.eq_ignore_ascii_case("base64") {
        let encoded: Vec<u8> = body
            .iter()
            .copied()
            .filter(|b| !b.is_ascii_whitespace())
            .collect();
        STANDARD
            .decode(encoded)
            .map_err(|_| GmailCallError::InvalidArgument)?
    } else if encoding.eq_ignore_ascii_case("quoted-printable") {
        let mut output = Vec::with_capacity(body.len());
        let mut i = 0;
        while i < body.len() {
            if body[i] == b'=' {
                if body.get(i + 1..i + 3) == Some(b"\r\n") {
                    i += 3;
                    continue;
                }
                if body.get(i + 1) == Some(&b'\n') {
                    i += 2;
                    continue;
                }
                let hex = body
                    .get(i + 1..i + 3)
                    .ok_or(GmailCallError::InvalidArgument)?;
                let hex = std::str::from_utf8(hex).map_err(|_| GmailCallError::InvalidArgument)?;
                output.push(
                    u8::from_str_radix(hex, 16).map_err(|_| GmailCallError::InvalidArgument)?,
                );
                i += 3;
            } else {
                output.push(body[i]);
                i += 1;
            }
        }
        output
    } else if encoding.is_empty()
        || encoding.eq_ignore_ascii_case("7bit")
        || encoding.eq_ignore_ascii_case("8bit")
        || encoding.eq_ignore_ascii_case("binary")
    {
        body.to_vec()
    } else {
        return Err(GmailCallError::InvalidArgument);
    };
    String::from_utf8(decoded).map_err(|_| GmailCallError::InvalidArgument)
}

fn add_forward_content(
    mail: &mut OutboundMail,
    raw: &[u8],
    mode: ForwardMode,
) -> Result<(), GmailCallError> {
    let (headers, _) = split_message(raw)?;
    let subject = raw_header(headers, "Subject").unwrap_or_default();
    mail.subject = forward_subject(&subject).map_err(|_| GmailCallError::InvalidArgument)?;
    match mode {
        ForwardMode::Quoted => {
            let text = text_part(raw, 0)?;
            mail.text
                .push_str("\n\n---------- Forwarded message ----------\n");
            for name in ["From", "Date", "Subject"] {
                mail.text.push_str(&format!(
                    "{name}: {}\n",
                    raw_header(headers, name).unwrap_or_default()
                ));
            }
            mail.text.push('\n');
            for line in text.lines() {
                mail.text.push_str("> ");
                mail.text.push_str(line.trim_end_matches('\r'));
                mail.text.push('\n');
            }
        }
        ForwardMode::Attachment => mail.attachments.push(Attachment {
            filename: "forwarded.eml".into(),
            content_type: "message/rfc822".into(),
            bytes: raw.to_vec(),
        }),
    }
    Ok(())
}

mod graphql;
pub use graphql::{draft_catalog_entries, register_draft_resolvers};

#[cfg(test)]
mod tests {
    use super::*;
    use noko_plugin_gmail_core::{GmailMode, GmailOpKind, mode_allows};
    #[test]
    fn ids_and_tier_are_confined() {
        assert!(mode_allows(GmailMode::Draft, GmailOpKind::DraftMutation));
        assert!(!mode_allows(GmailMode::Reader, GmailOpKind::DraftMutation));
        for id in [
            "",
            "abc/trash",
            "abc/attachments/x",
            "..",
            "a?b",
            "a#b",
            "a%b",
        ] {
            assert!(validate_id(id).is_err());
        }
        assert!(validate_id("abc_123-DEF").is_ok());
    }
    fn sample_mail() -> OutboundMail {
        OutboundMail {
            from: "sender@example.test".into(),
            to: vec!["recipient@example.test".into()],
            cc: vec![],
            subject: "Hello".into(),
            text: "Text".into(),
            attachments: vec![],
            in_reply_to: None,
            references: vec![],
        }
    }

    #[test]
    fn mime_payload_and_catalog() {
        let value = message(&sample_mail(), Some("thread_1")).unwrap();
        assert_eq!(value["message"]["threadId"], "thread_1");
        let raw = URL_SAFE_NO_PAD
            .decode(value["message"]["raw"].as_str().unwrap())
            .unwrap();
        let raw = String::from_utf8(raw).unwrap();
        assert!(raw.contains("Subject: Hello\r\n"));
        assert!(raw.contains("To: recipient@example.test\r\n"));
        assert_eq!(draft_catalog_entries().len(), 7);
        assert!(message(&sample_mail(), Some("abc/trash")).is_err());
    }

    #[test]
    fn oversize_rejected_before_request() {
        let mut mail = sample_mail();
        mail.text = "x".repeat(noko_plugin_gmail_outbound::MAX_MESSAGE_BYTES + 1);
        assert!(matches!(
            message(&mail, None),
            Err(GmailCallError::InvalidArgument)
        ));
    }
    #[test]
    fn reader_has_no_draft_dependency() {
        let reader_manifest = include_str!("../../../../../bins/noko-gmail-reader/Cargo.toml");
        assert!(!reader_manifest.contains("noko-plugin-gmail-draft"));
        assert!(!reader_manifest.contains("noko-plugin-gmail-outbound"));
    }
    #[test]
    fn reply_metadata_populates_mime_and_thread() {
        let original = json!({"threadId":"thread_1", "payload":{"headers":[
            {"name":"message-id", "value":"<new@example.test>"},
            {"name":"References", "value":"<old@example.test>"},
            {"name":"Subject", "value":"Topic"}
        ]}});
        let mut mail = sample_mail();
        let thread = apply_reply_metadata(&original, &mut mail).unwrap();
        let payload = message(&mail, Some(thread)).unwrap();
        let mime = String::from_utf8(
            URL_SAFE_NO_PAD
                .decode(payload["message"]["raw"].as_str().unwrap())
                .unwrap(),
        )
        .unwrap();
        assert!(mime.contains("Subject: Re: Topic\r\n"));
        assert!(mime.contains("In-Reply-To: <new@example.test>\r\n"));
        assert!(mime.contains("References: <old@example.test> <new@example.test>\r\n"));
        assert_eq!(payload["message"]["threadId"], "thread_1");
        let mut invalid = original.clone();
        invalid["threadId"] = json!("abc/trash");
        assert!(apply_reply_metadata(&invalid, &mut mail).is_err());
    }

    const ORIGINAL: &[u8] = b"From: author@example.test\r\nDate: Thu, 1 Jan 1970 00:00:00 +0000\r\nSubject: Topic\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\nUXVvdGVkIG9yaWdpbmFs";

    #[test]
    fn forward_quoted_contains_original_text_and_headers() {
        let mut mail = sample_mail();
        add_forward_content(&mut mail, ORIGINAL, ForwardMode::Quoted).unwrap();
        assert!(mail.text.contains("From: author@example.test\nDate: Thu, 1 Jan 1970 00:00:00 +0000\nSubject: Topic\n\n> Quoted original"));
        let mime = String::from_utf8(mail.to_mime().unwrap()).unwrap();
        assert!(mime.contains("Subject: Fwd: Topic\r\n"));
        let decoded = text_part(mime.as_bytes(), 0).unwrap();
        assert!(decoded.contains("> Quoted original"));
    }

    #[test]
    fn forward_attachment_contains_original_message() {
        let mut mail = sample_mail();
        add_forward_content(&mut mail, ORIGINAL, ForwardMode::Attachment).unwrap();
        assert_eq!(mail.attachments[0].bytes, ORIGINAL);
        let mime = String::from_utf8(mail.to_mime().unwrap()).unwrap();
        assert!(mime.contains("Subject: Fwd: Topic\r\n"));
        assert!(mime.contains("filename=\"forwarded.eml\""));
        assert!(mime.contains("message/rfc822"));
    }
}
