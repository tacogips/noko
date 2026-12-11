#![forbid(unsafe_code)]
//! Gmail sending operations and GraphQL registration.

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
pub use noko_plugin_gmail_draft::ForwardMode;
use noko_plugin_gmail_draft::validate_id;
use noko_plugin_gmail_outbound::{Attachment, OutboundMail, forward_subject, reply_headers};
use noko_plugin_gmail_read as _;
use noko_tool_kit::{
    catalog::{ArgDef, Operation, OperationKind, TypeRef},
    graphql::{Resolver, ResolverFuture, ResolverMap, runtime::ResolverError},
};
use serde_json::{Map, Value, json};

fn resource_path(collection: &str, id: &str) -> Result<GmailPath, GmailCallError> {
    validate_id(id)?;
    GmailPath::new(collection)?.segment(id)
}

/// Send a MIME message, optionally within a thread.
pub async fn send_message(
    ctx: &GmailCallContext,
    mail: &OutboundMail,
    thread_id: Option<&str>,
) -> Result<Value, GmailCallError> {
    if let Some(id) = thread_id {
        validate_id(id)?;
    }
    let raw = mail
        .to_mime()
        .map_err(|_| GmailCallError::InvalidArgument)?;
    if raw.len() > 5 * 1024 * 1024 {
        let mut metadata = json!({});
        if let Some(id) = thread_id {
            metadata["threadId"] = json!(id);
        }
        let path = GmailPath::new("messages")?
            .segment("send")?
            .upload()
            .query("uploadType", "resumable");
        return ctx.upload_resumable(&path, metadata, raw).await;
    }
    let mut payload = json!({"raw": URL_SAFE_NO_PAD.encode(raw)});
    if let Some(id) = thread_id {
        payload["threadId"] = json!(id);
    }
    ctx.mutate_json(
        Method::POST,
        &GmailPath::new("messages")?.segment("send")?,
        Some(payload),
    )
    .await
}

/// Send an existing draft.
pub async fn send_draft(ctx: &GmailCallContext, id: &str) -> Result<Value, GmailCallError> {
    validate_id(id)?;
    ctx.mutate_json(
        Method::POST,
        &GmailPath::new("drafts")?.segment("send")?,
        Some(json!({"id": id})),
    )
    .await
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

/// Send a reply threaded to the original message. This operation is non-idempotent.
pub async fn reply_message(
    ctx: &GmailCallContext,
    original_id: &str,
    mut mail: OutboundMail,
) -> Result<Value, GmailCallError> {
    // Validate outgoing content before fetching the original.
    mail.to_mime()
        .map_err(|_| GmailCallError::InvalidArgument)?;
    let original = metadata(ctx, original_id).await?;
    let thread = apply_reply_metadata(&original, &mut mail)?;
    send_message(ctx, &mail, Some(thread)).await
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

/// Send a forward of the original message. This operation is non-idempotent.
pub async fn forward_message(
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
    // Serialization enforces the size cap.
    send_message(ctx, &mail, None).await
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
pub use graphql::{register_send_resolvers, send_catalog_entries};

#[cfg(test)]
mod tests {
    use super::*;
    use noko_plugin_gmail_core::client::GmailHttpClient;
    use noko_plugin_gmail_core::{GmailMode, GmailOpKind, mode_allows};
    use std::time::Duration;
    use tokio_util::sync::CancellationToken;

    fn mail() -> OutboundMail {
        OutboundMail {
            from: "sender@example.test".into(),
            to: vec!["recipient@example.test".into()],
            cc: vec![],
            subject: "Hello".into(),
            text: "Body".into(),
            attachments: vec![],
            in_reply_to: None,
            references: vec![],
        }
    }

    #[test]
    fn sender_tier_and_catalog() {
        assert!(mode_allows(GmailMode::Sender, GmailOpKind::SendMutation));
        assert!(!mode_allows(GmailMode::Draft, GmailOpKind::SendMutation));
        assert_eq!(send_catalog_entries().len(), 4);
    }

    #[test]
    fn reply_sets_thread_headers() {
        let original = json!({"threadId":"thread_1", "payload":{"headers":[
            {"name":"Message-ID", "value":"<new@example.test>"},
            {"name":"References", "value":"<old@example.test>"},
            {"name":"Subject", "value":"Topic"}
        ]}});
        let mut outgoing = mail();
        assert_eq!(
            apply_reply_metadata(&original, &mut outgoing).unwrap(),
            "thread_1"
        );
        let mime = String::from_utf8(outgoing.to_mime().unwrap()).unwrap();
        assert!(mime.contains("Subject: Re: Topic\r\n"));
        assert!(mime.contains("In-Reply-To: <new@example.test>\r\n"));
        assert!(mime.contains("References: <old@example.test> <new@example.test>\r\n"));
    }

    #[test]
    fn forward_preserves_original() {
        let original = b"From: author@example.test\r\nSubject: Topic\r\nContent-Type: text/plain\r\n\r\nOriginal";
        let mut outgoing = mail();
        add_forward_content(&mut outgoing, original, ForwardMode::Quoted).unwrap();
        assert_eq!(outgoing.subject, "Fwd: Topic");
        assert!(outgoing.text.contains("> Original"));
    }

    #[tokio::test]
    async fn invalid_ids_are_rejected_before_transport() {
        let ctx = GmailCallContext::new(
            GmailHttpClient::new(Duration::from_secs(1)),
            "test".into(),
            CancellationToken::new(),
            0,
        );
        for id in [
            "",
            "abc/trash",
            "abc/attachments/x",
            "..",
            "x?y",
            "x#y",
            "x%y",
        ] {
            assert!(matches!(
                send_draft(&ctx, id).await,
                Err(GmailCallError::InvalidArgument)
            ));
            assert!(matches!(
                reply_message(&ctx, id, mail()).await,
                Err(GmailCallError::InvalidArgument)
            ));
            assert!(matches!(
                forward_message(&ctx, id, mail(), ForwardMode::Quoted).await,
                Err(GmailCallError::InvalidArgument)
            ));
        }
    }
}
