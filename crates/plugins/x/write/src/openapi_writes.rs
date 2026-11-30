//! Single-request OpenAPI mutations and their generic result projection.

use crate::mutations::MutationRequest;
use noko_plugin_x_core::error::XErrorCode;
use serde_json::{Value, json};
use std::collections::BTreeMap;

/// A validated OpenAPI mutation.
#[derive(Debug)]
pub struct OpenApiWrite {
    field: String,
    id: String,
    hidden: Option<bool>,
    extended: Option<MutationRequest>,
}

/// Whether this module supports the named mutation.
#[must_use]
pub fn supports(field: &str) -> bool {
    matches!(
        field,
        "hideReply"
            | "blockDirectMessages"
            | "unblockDirectMessages"
            | "deleteCommunityNote"
            | "deleteWebhook"
            | "validateWebhook"
            | "finalizeMediaUpload"
            | "initializeChatConversationKeys"
            | "markChatConversationRead"
            | "sendChatTypingIndicator"
            | "createComplianceJob"
            | "createCommunityNote"
            | "evaluateCommunityNote"
            | "createMediaMetadata"
            | "deleteMediaSubtitles"
            | "createWebhook"
            | "replayWebhook"
            | "createAccountActivitySubscription"
            | "deleteAccountActivitySubscription"
            | "createActivitySubscription"
            | "updateActivitySubscription"
            | "deleteActivitySubscription"
            | "sendEncryptedChatMessage"
            | "initializeChatGroup"
    )
}

/// Fields exposed by the upstream `OpenAPIResult` type.
#[must_use]
pub fn selection_allowed(selection: &str) -> bool {
    matches!(selection, "ok" | "payload")
}

// Encode an individual path component without permitting URL traversal.
fn escape_id(id: &str) -> Result<String, XErrorCode> {
    if id.trim().is_empty() || matches!(id, "." | "..") {
        return Err(XErrorCode::ValidationError);
    }
    let mut encoded = String::new();
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    for byte in id.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~') {
            encoded.push(char::from(byte));
        } else {
            encoded.push('%');
            encoded.push(char::from(HEX[usize::from(byte >> 4)]));
            encoded.push(char::from(HEX[usize::from(byte & 15)]));
        }
    }
    Ok(encoded)
}

impl OpenApiWrite {
    /// Validate the exact argument set before any provider request.
    pub fn new(field: &str, mut args: BTreeMap<String, Value>) -> Result<Self, XErrorCode> {
        if let Some(request) = extended_request(field, &mut args)? {
            if !args.is_empty() {
                return Err(XErrorCode::ValidationError);
            }
            return Ok(Self {
                field: field.into(),
                id: String::new(),
                hidden: None,
                extended: Some(request),
            });
        }
        let id_name = match field {
            "hideReply" => "postId",
            "blockDirectMessages" | "unblockDirectMessages" => "userId",
            "deleteWebhook" | "validateWebhook" => "webhookId",
            "finalizeMediaUpload" => "mediaId",
            "deleteCommunityNote"
            | "initializeChatConversationKeys"
            | "markChatConversationRead"
            | "sendChatTypingIndicator" => "id",
            _ => return Err(XErrorCode::ValidationError),
        };
        let id = args
            .remove(id_name)
            .and_then(|v| v.as_str().map(str::to_owned))
            .ok_or(XErrorCode::ValidationError)?;
        let id = escape_id(&id)?;
        let hidden = if field == "hideReply" {
            Some(
                args.remove("hidden")
                    .and_then(|v| v.as_bool())
                    .ok_or(XErrorCode::ValidationError)?,
            )
        } else {
            None
        };
        if !args.is_empty() {
            return Err(XErrorCode::ValidationError);
        }
        Ok(Self {
            field: field.into(),
            id,
            hidden,
            extended: None,
        })
    }

    /// Produce the upstream method, path and optional JSON body.
    pub fn request(&self) -> Result<MutationRequest, XErrorCode> {
        if let Some(request) = &self.extended {
            return Ok(request.clone());
        }
        let id = &self.id;
        let (method, path) = match self.field.as_str() {
            "hideReply" => ("PUT", format!("/2/tweets/{id}/hidden")),
            "blockDirectMessages" => ("POST", format!("/2/users/{id}/dm/block")),
            "unblockDirectMessages" => ("POST", format!("/2/users/{id}/dm/unblock")),
            "deleteCommunityNote" => ("DELETE", format!("/2/notes/{id}")),
            "deleteWebhook" => ("DELETE", format!("/2/webhooks/{id}")),
            "validateWebhook" => ("PUT", format!("/2/webhooks/{id}")),
            "finalizeMediaUpload" => ("POST", format!("/2/media/upload/{id}/finalize")),
            "initializeChatConversationKeys" => {
                ("POST", format!("/2/chat/conversations/{id}/keys"))
            }
            "markChatConversationRead" => ("POST", format!("/2/chat/conversations/{id}/read")),
            "sendChatTypingIndicator" => ("POST", format!("/2/chat/conversations/{id}/typing")),
            _ => return Err(XErrorCode::InternalError),
        };
        Ok(MutationRequest {
            method,
            path,
            body: self.hidden.map(|value| json!({"hidden":value})),
        })
    }

    /// Project the entire parsed provider response into `OpenAPIResult`.
    #[must_use]
    pub fn project(&self, response: &Value) -> Value {
        json!({"ok":true,"payload":response})
    }
}

fn string_arg(
    args: &mut BTreeMap<String, Value>,
    key: &str,
    required: bool,
) -> Result<Option<String>, XErrorCode> {
    match args.remove(key) {
        Some(Value::String(value)) if required && !value.trim().is_empty() => Ok(Some(value)),
        Some(Value::String(value)) if !required => {
            let trimmed = value.trim();
            Ok((!trimmed.is_empty()).then(|| trimmed.to_owned()))
        }
        None if !required => Ok(None),
        _ => Err(XErrorCode::ValidationError),
    }
}

fn path_arg(args: &mut BTreeMap<String, Value>, key: &str) -> Result<String, XErrorCode> {
    escape_id(&string_arg(args, key, true)?.ok_or(XErrorCode::ValidationError)?)
}

fn extended_request(
    field: &str,
    args: &mut BTreeMap<String, Value>,
) -> Result<Option<MutationRequest>, XErrorCode> {
    let (method, path, parameters): (&str, String, &[(&str, &str, bool)]) = match field {
        "createComplianceJob" => (
            "POST",
            "/2/compliance/jobs".into(),
            &[("type", "type", true), ("name", "name", true)],
        ),
        "createCommunityNote" => (
            "POST",
            "/2/notes".into(),
            &[
                ("postId", "post_id", true),
                ("classification", "classification", true),
                ("text", "text", true),
            ],
        ),
        "evaluateCommunityNote" => (
            "POST",
            "/2/evaluate_note".into(),
            &[("postId", "post_id", true), ("noteText", "note_text", true)],
        ),
        "createMediaMetadata" => (
            "POST",
            "/2/media/metadata".into(),
            &[("mediaId", "id", true), ("altText", "alt_text", true)],
        ),
        "deleteMediaSubtitles" => (
            "DELETE",
            "/2/media/subtitles".into(),
            &[
                ("mediaId", "id", true),
                ("languageCode", "language_code", true),
            ],
        ),
        "createWebhook" => ("POST", "/2/webhooks".into(), &[("url", "url", true)]),
        "replayWebhook" => (
            "POST",
            "/2/webhooks/replay".into(),
            &[
                ("webhookId", "webhook_id", true),
                ("fromDate", "from_date", true),
                ("toDate", "to_date", true),
            ],
        ),
        "createAccountActivitySubscription" => (
            "POST",
            format!(
                "/2/account_activity/webhooks/{}/subscriptions/all",
                path_arg(args, "webhookId")?
            ),
            &[],
        ),
        "deleteAccountActivitySubscription" => (
            "DELETE",
            format!(
                "/2/account_activity/webhooks/{}/subscriptions/{}/all",
                path_arg(args, "webhookId")?,
                path_arg(args, "userId")?
            ),
            &[],
        ),
        "createActivitySubscription" => (
            "POST",
            "/2/activity/subscriptions".into(),
            &[
                ("eventType", "event_type", true),
                ("filter", "filter", true),
                ("tag", "tag", false),
                ("webhookId", "webhook_id", false),
            ],
        ),
        "updateActivitySubscription" => (
            "PUT",
            format!(
                "/2/activity/subscriptions/{}",
                path_arg(args, "subscriptionId")?
            ),
            &[
                ("eventType", "event_type", false),
                ("filter", "filter", false),
                ("tag", "tag", false),
                ("webhookId", "webhook_id", false),
            ],
        ),
        "deleteActivitySubscription" => (
            "DELETE",
            format!(
                "/2/activity/subscriptions/{}",
                path_arg(args, "subscriptionId")?
            ),
            &[],
        ),
        "sendEncryptedChatMessage" => (
            "POST",
            format!("/2/chat/conversations/{}/messages", path_arg(args, "id")?),
            &[
                ("messageId", "message_id", true),
                (
                    "encodedMessageCreateEvent",
                    "encoded_message_create_event",
                    true,
                ),
                (
                    "encodedMessageEventSignature",
                    "encoded_message_event_signature",
                    false,
                ),
                ("conversationToken", "conversation_token", false),
            ],
        ),
        "initializeChatGroup" => ("POST", "/2/chat/conversations/group/initialize".into(), &[]),
        _ => return Ok(None),
    };
    let mut body = serde_json::Map::new();
    for &(key, upstream, required) in parameters {
        if let Some(value) = string_arg(args, key, required)? {
            body.insert(upstream.into(), Value::String(value));
        }
    }
    for (key, upstream) in match field {
        "createComplianceJob" => &[("resumable", "resumable")][..],
        "createCommunityNote" => &[("testMode", "test_mode")][..],
        _ => &[],
    } {
        match args.remove(*key) {
            Some(Value::Bool(value)) => {
                body.insert((*upstream).into(), Value::Bool(value));
            }
            None if field == "createCommunityNote" => {
                body.insert((*upstream).into(), Value::Bool(true));
            }
            None => {}
            _ => return Err(XErrorCode::ValidationError),
        }
    }
    if field == "createCommunityNote" {
        let classification = body
            .remove("classification")
            .ok_or(XErrorCode::ValidationError)?;
        let text = body.remove("text").ok_or(XErrorCode::ValidationError)?;
        body.insert(
            "info".into(),
            json!({"classification":classification,"text":text}),
        );
    } else if field == "createMediaMetadata" {
        let alt_text = body.remove("alt_text").ok_or(XErrorCode::ValidationError)?;
        body.insert("metadata".into(), json!({"alt_text":alt_text}));
    }
    Ok(Some(MutationRequest {
        method,
        path,
        body: (!body.is_empty()).then_some(Value::Object(body)),
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn optional_strings_are_trimmed_or_omitted() {
        let request = OpenApiWrite::new(
            "createActivitySubscription",
            BTreeMap::from([
                ("eventType".into(), json!(" event ")),
                ("filter".into(), json!(" filter ")),
                ("tag".into(), json!("  ")),
                ("webhookId".into(), json!("  42  ")),
            ]),
        )
        .unwrap()
        .request()
        .unwrap();
        assert_eq!(
            request.body,
            Some(json!({"event_type":" event ","filter":" filter ","webhook_id":"42"}))
        );
    }

    #[test]
    fn extended_requests_use_canonical_bodies_and_validate_inputs() {
        let note = OpenApiWrite::new(
            "createCommunityNote",
            BTreeMap::from([
                ("postId".into(), json!("42")),
                (
                    "classification".into(),
                    json!("MISINFORMED_OR_POTENTIALLY_MISLEADING"),
                ),
                ("text".into(), json!("context")),
            ]),
        )
        .unwrap()
        .request()
        .unwrap();
        assert_eq!(
            note.body,
            Some(
                json!({"post_id":"42","test_mode":true,"info":{"classification":"MISINFORMED_OR_POTENTIALLY_MISLEADING","text":"context"}})
            )
        );
        let metadata = OpenApiWrite::new(
            "createMediaMetadata",
            BTreeMap::from([
                ("mediaId".into(), json!("7")),
                ("altText".into(), json!("alt")),
            ]),
        )
        .unwrap()
        .request()
        .unwrap();
        assert_eq!(
            metadata.body,
            Some(json!({"id":"7","metadata":{"alt_text":"alt"}}))
        );
        let subscription = OpenApiWrite::new(
            "deleteAccountActivitySubscription",
            BTreeMap::from([
                ("webhookId".into(), json!("a/b")),
                ("userId".into(), json!("7")),
            ]),
        )
        .unwrap()
        .request()
        .unwrap();
        assert_eq!(
            subscription.path,
            "/2/account_activity/webhooks/a%2Fb/subscriptions/7/all"
        );
        let group = OpenApiWrite::new("initializeChatGroup", BTreeMap::new())
            .unwrap()
            .request()
            .unwrap();
        assert_eq!(
            (group.method, group.path.as_str(), group.body),
            ("POST", "/2/chat/conversations/group/initialize", None)
        );
        assert!(
            OpenApiWrite::new(
                "createComplianceJob",
                BTreeMap::from([
                    ("type".into(), json!("tweets")),
                    ("name".into(), json!("name")),
                    ("resumable".into(), json!("true"))
                ])
            )
            .is_err()
        );
        assert!(
            OpenApiWrite::new(
                "createWebhook",
                BTreeMap::from([
                    ("url".into(), json!("https://example.test")),
                    ("extra".into(), json!("bad"))
                ])
            )
            .is_err()
        );
    }

    #[test]
    fn maps_all_supported_requests_and_projects_complete_payload() {
        for (field, key, method, expected) in [
            ("hideReply", "postId", "PUT", "/2/tweets/42/hidden"),
            (
                "blockDirectMessages",
                "userId",
                "POST",
                "/2/users/42/dm/block",
            ),
            (
                "unblockDirectMessages",
                "userId",
                "POST",
                "/2/users/42/dm/unblock",
            ),
            ("deleteCommunityNote", "id", "DELETE", "/2/notes/42"),
            ("deleteWebhook", "webhookId", "DELETE", "/2/webhooks/42"),
            ("validateWebhook", "webhookId", "PUT", "/2/webhooks/42"),
            (
                "finalizeMediaUpload",
                "mediaId",
                "POST",
                "/2/media/upload/42/finalize",
            ),
            (
                "initializeChatConversationKeys",
                "id",
                "POST",
                "/2/chat/conversations/42/keys",
            ),
            (
                "markChatConversationRead",
                "id",
                "POST",
                "/2/chat/conversations/42/read",
            ),
            (
                "sendChatTypingIndicator",
                "id",
                "POST",
                "/2/chat/conversations/42/typing",
            ),
        ] {
            let mut args = BTreeMap::from([(key.to_string(), json!("42"))]);
            if field == "hideReply" {
                args.insert("hidden".into(), json!(false));
            }
            let op = OpenApiWrite::new(field, args).unwrap();
            let req = op.request().unwrap();
            assert_eq!((req.method, req.path.as_str()), (method, expected));
            assert_eq!(
                req.body,
                (field == "hideReply").then(|| json!({"hidden":false}))
            );
            assert_eq!(
                op.project(&json!({"data":{"id":"9"},"meta":{"a":1}})),
                json!({"ok":true,"payload":{"data":{"id":"9"},"meta":{"a":1}}})
            );
        }
    }

    #[test]
    fn escapes_path_components_and_rejects_bad_arguments() {
        let args = BTreeMap::from([("webhookId".into(), json!("a/b?c"))]);
        assert_eq!(
            OpenApiWrite::new("deleteWebhook", args)
                .unwrap()
                .request()
                .unwrap()
                .path,
            "/2/webhooks/a%2Fb%3Fc"
        );
        for id in ["", ".", ".."] {
            assert!(
                OpenApiWrite::new(
                    "deleteWebhook",
                    BTreeMap::from([("webhookId".into(), json!(id))])
                )
                .is_err()
            );
        }
        assert!(
            OpenApiWrite::new(
                "hideReply",
                BTreeMap::from([
                    ("postId".into(), json!("1")),
                    ("hidden".into(), json!("false"))
                ])
            )
            .is_err()
        );
    }
}
