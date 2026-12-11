//! Single-attempt Graph mutation execution.
use bytes::Bytes;
use http::Method;
use noko_plugin_instagram_core::transport::{LoginMode, execute_once, graph_request};
use serde_json::Value;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

#[cfg(test)]
tokio::task_local! {
    static LOOPBACK_ORIGIN: String;
}

#[cfg(test)]
fn loopback_request(mut request: http::Request<Bytes>) -> http::Request<Bytes> {
    let _ = LOOPBACK_ORIGIN.try_with(|origin| {
        let target = request.uri().path_and_query().expect("request target");
        *request.uri_mut() = format!("{origin}{target}").parse().expect("loopback URI");
    });
    request
}

/// Mutation endpoint selection, with target identifiers as path segments.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Operation {
    CreateMedia,
    CreateResumableContainer,
    PublishMedia,
    ReplyComment,
    HideComment,
    UnhideComment,
    SetCommentsEnabled,
    ReplyMention,
    DeleteComment,
    SendMessage,
    PrivateReply,
    React,
    SenderAction,
    UploadAttachment,
    MessageProfile,
    UpdateProductTags,
    SubmitProductAppeal,
}

/// Graph writer with an isolated, zeroizing credential.
pub struct WriterService {
    mode: LoginMode,
    token: Zeroizing<String>,
    scopes: Vec<String>,
    features: Vec<String>,
}
impl WriterService {
    pub fn new(mode: LoginMode, token: String) -> Self {
        Self {
            mode,
            token: Zeroizing::new(token),
            scopes: Vec::new(),
            features: Vec::new(),
        }
    }

    /// Attach explicitly declared scopes and features; absent scopes deny messaging.
    pub fn with_authorization(mut self, scopes: Vec<String>, features: Vec<String>) -> Self {
        self.scopes = scopes;
        self.features = features;
        self
    }

    /// Execute a selected operation exactly once. Confirmation and capability checks must precede this call.
    pub async fn execute(
        &self,
        operation: Operation,
        target: &str,
        payload: Value,
        cancel: &CancellationToken,
    ) -> Result<Value, &'static str> {
        let request = self.request(operation, target, payload)?;
        #[cfg(test)]
        let request = loopback_request(request);
        let response = execute_once(request, cancel).await?;
        serde_json::from_slice(&response).map_err(|_| "DECODING_FAILED")
    }

    /// Construct a request without executing it, for preflight and testing.
    pub fn request(
        &self,
        operation: Operation,
        target: &str,
        mut payload: Value,
    ) -> Result<http::Request<Bytes>, &'static str> {
        if target.is_empty()
            || !target
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
        {
            return Err("INPUT_INVALID");
        }
        if matches!(
            operation,
            Operation::SendMessage
                | Operation::MessageProfile
                | Operation::PrivateReply
                | Operation::React
                | Operation::SenderAction
                | Operation::UploadAttachment
        ) {
            let human_agent = payload.get("tag").and_then(Value::as_str) == Some("HUMAN_AGENT");
            let auth_op = match operation {
                Operation::MessageProfile => crate::authorization::MessagingOperation::Profile,
                Operation::PrivateReply => crate::authorization::MessagingOperation::PrivateReply,
                Operation::React => crate::authorization::MessagingOperation::React,
                Operation::SenderAction => crate::authorization::MessagingOperation::SenderAction,
                Operation::UploadAttachment => {
                    crate::authorization::MessagingOperation::UploadAttachment
                }
                _ if payload.pointer("/recipient/comment_id").is_some() => {
                    crate::authorization::MessagingOperation::PrivateReply
                }
                _ => crate::authorization::MessagingOperation::Send,
            };
            crate::authorization::authorize_messaging(
                self.mode,
                auth_op,
                &self.scopes,
                &self.features,
                human_agent,
            )?;
        }
        let object = payload.as_object().ok_or("INPUT_INVALID")?;
        let required_text = |key: &str| -> Result<(), &'static str> {
            object
                .get(key)
                .and_then(Value::as_str)
                .filter(|text| !text.trim().is_empty())
                .map(|_| ())
                .ok_or("INPUT_INVALID")
        };
        match operation {
            Operation::CreateMedia => {
                let urls: Vec<_> = ["image_url", "video_url"]
                    .into_iter()
                    .filter_map(|key| object.get(key))
                    .collect();
                let carousel = object
                    .get("children")
                    .and_then(Value::as_str)
                    .is_some_and(|value| !value.trim().is_empty());
                if urls.len() + usize::from(carousel) != 1 {
                    return Err("INPUT_INVALID");
                }
                if let Some(value) = urls.first() {
                    let url = url::Url::parse(value.as_str().ok_or("INPUT_INVALID")?)
                        .map_err(|_| "INPUT_INVALID")?;
                    if url.scheme() != "https"
                        || url.host_str().is_none()
                        || !url.username().is_empty()
                        || url.password().is_some()
                    {
                        return Err("INPUT_INVALID");
                    }
                }
            }
            Operation::PublishMedia => required_text("creation_id")?,
            Operation::ReplyComment => required_text("message")?,
            Operation::SetCommentsEnabled => {
                if object.len() != 1 || !object.get("comments").is_some_and(Value::is_boolean) {
                    return Err("INPUT_INVALID");
                }
            }
            Operation::DeleteComment => {
                if !object.is_empty() {
                    return Err("INPUT_INVALID");
                }
            }
            Operation::SubmitProductAppeal => {
                required_text("product_id")?;
                required_text("reason")?;
            }
            _ => {}
        }
        if operation == Operation::SubmitProductAppeal {
            let obj = payload.as_object_mut().ok_or("INPUT_INVALID")?;
            if obj.contains_key("appeal_reason") {
                return Err("INPUT_INVALID");
            }
            let reason = obj.remove("reason").ok_or("INPUT_INVALID")?;
            obj.insert("appeal_reason".to_owned(), reason);
        }
        if matches!(
            operation,
            Operation::SendMessage
                | Operation::PrivateReply
                | Operation::React
                | Operation::SenderAction
                | Operation::UploadAttachment
        ) {
            let recipient_key = if operation == Operation::PrivateReply {
                "comment_id"
            } else {
                "id"
            };
            payload
                .pointer(&format!("/recipient/{recipient_key}"))
                .and_then(Value::as_str)
                .filter(|id| {
                    !id.is_empty()
                        && id
                            .bytes()
                            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
                })
                .ok_or("INPUT_INVALID")?;
            if matches!(
                operation,
                Operation::SendMessage | Operation::PrivateReply | Operation::UploadAttachment
            ) {
                let message = payload
                    .get("message")
                    .and_then(Value::as_object)
                    .ok_or("INPUT_INVALID")?;
                let text = message
                    .get("text")
                    .and_then(Value::as_str)
                    .filter(|s| !s.trim().is_empty());
                let attachment = message.get("attachment").and_then(Value::as_object);
                if usize::from(text.is_some()) + usize::from(attachment.is_some()) != 1 {
                    return Err("INPUT_INVALID");
                }
                if operation == Operation::PrivateReply && text.is_none() {
                    return Err("INPUT_INVALID");
                }
                if payload.get("tag").and_then(Value::as_str) == Some("HUMAN_AGENT")
                    && (text.is_none() || message.contains_key("quick_replies"))
                {
                    return Err("INPUT_INVALID");
                }
                if let Some(replies) = message.get("quick_replies") {
                    let value =
                        serde_json::json!({"text":text.ok_or("INPUT_INVALID")?, "replies":replies});
                    crate::schema::validate(
                        crate::schema::Schema::QuickReplies,
                        &serde_json::to_vec(&value).map_err(|_| "INPUT_INVALID")?,
                    )?;
                }
                if let Some(attachment) = attachment {
                    let kind = attachment
                        .get("type")
                        .and_then(Value::as_str)
                        .ok_or("INPUT_INVALID")?;
                    let content = attachment
                        .get("payload")
                        .and_then(Value::as_object)
                        .ok_or("INPUT_INVALID")?;
                    if kind == "MEDIA_SHARE"
                        && !self
                            .features
                            .iter()
                            .any(|f| f == "owned_messaging_media_fixture")
                    {
                        return Err("PERMISSION_DENIED");
                    }
                    if let Some(raw) = content.get("url") {
                        let url = url::Url::parse(raw.as_str().ok_or("INPUT_INVALID")?)
                            .map_err(|_| "INPUT_INVALID")?;
                        if url.scheme() != "https"
                            || url.host_str().is_none()
                            || !url.username().is_empty()
                            || url.password().is_some()
                        {
                            return Err("INPUT_INVALID");
                        }
                    }
                    if kind == "template"
                        && content.get("template_type").and_then(Value::as_str) == Some("button")
                    {
                        let value = serde_json::json!({"kind":"button","text":content.get("text"),"buttons":content.get("buttons")});
                        crate::schema::validate(
                            crate::schema::Schema::ButtonTemplate,
                            &serde_json::to_vec(&value).map_err(|_| "INPUT_INVALID")?,
                        )?;
                    }
                }
            } else {
                if !payload
                    .get("sender_action")
                    .and_then(Value::as_str)
                    .is_some_and(|s| !s.trim().is_empty())
                {
                    return Err("INPUT_INVALID");
                }
                if operation == Operation::React {
                    for key in ["message_id", "reaction"] {
                        if !payload
                            .pointer(&format!("/message_reaction/{key}"))
                            .and_then(Value::as_str)
                            .is_some_and(|s| !s.trim().is_empty())
                        {
                            return Err("INPUT_INVALID");
                        }
                    }
                }
            }
        }
        if operation == Operation::CreateResumableContainer {
            let obj = payload.as_object_mut().ok_or("INPUT_INVALID")?;
            if obj.contains_key("media_type") || obj.contains_key("upload_type") {
                return Err("INPUT_INVALID");
            }
            obj.insert("media_type".into(), Value::String("REELS".into()));
            obj.insert("upload_type".into(), Value::String("resumable".into()));
        } else if operation == Operation::HideComment || operation == Operation::UnhideComment {
            let obj = payload.as_object_mut().ok_or("INPUT_INVALID")?;
            if !obj.is_empty() {
                return Err("INPUT_INVALID");
            }
            obj.insert(
                "hide".into(),
                Value::Bool(operation == Operation::HideComment),
            );
        } else if operation == Operation::UpdateProductTags {
            let serialized = serde_json::to_vec(&payload).map_err(|_| "INPUT_INVALID")?;
            crate::schema::validate(crate::schema::Schema::ProductTags, &serialized)?;
            let tags = payload.get("tags").cloned().ok_or("INPUT_INVALID")?;
            payload = serde_json::json!({"updated_tags": tags});
        } else if operation == Operation::MessageProfile {
            let schema = if payload.get("ice_breakers").is_some() {
                crate::schema::Schema::IceBreakers
            } else {
                crate::schema::Schema::PersistentMenu
            };
            let serialized = serde_json::to_vec(&payload).map_err(|_| "INPUT_INVALID")?;
            crate::schema::validate(schema, &serialized)?;
            if schema == crate::schema::Schema::PersistentMenu {
                payload = serde_json::json!({"persistent_menu": payload["items"].clone()});
            }
        }
        let (method, suffix) = match operation {
            Operation::CreateMedia | Operation::CreateResumableContainer => {
                (Method::POST, "/media")
            }
            Operation::PublishMedia => (Method::POST, "/media_publish"),
            Operation::ReplyComment => (Method::POST, "/replies"),
            Operation::HideComment | Operation::UnhideComment | Operation::SetCommentsEnabled => {
                (Method::POST, "")
            }
            Operation::ReplyMention => (Method::POST, "/mentions"),
            Operation::DeleteComment => (Method::DELETE, ""),
            Operation::SendMessage
            | Operation::PrivateReply
            | Operation::React
            | Operation::SenderAction => (Method::POST, "/messages"),
            Operation::UploadAttachment => (Method::POST, "/message_attachments"),
            Operation::MessageProfile => (Method::POST, "/messenger_profile"),
            Operation::UpdateProductTags => (Method::POST, "/product_tags"),
            Operation::SubmitProductAppeal => (Method::POST, "/product_appeal"),
        };
        let messaging = matches!(
            operation,
            Operation::SendMessage
                | Operation::MessageProfile
                | Operation::PrivateReply
                | Operation::React
                | Operation::SenderAction
                | Operation::UploadAttachment
        );
        payload.sort_all_objects();
        let object = payload.as_object().ok_or("INPUT_INVALID")?;
        let body = if messaging {
            serde_json::to_vec(&payload).map_err(|_| "INPUT_INVALID")?
        } else {
            let mut encoded = url::form_urlencoded::Serializer::new(String::new());
            for (key, value) in object {
                let encoded_value = match value {
                    Value::String(text) => text.clone(),
                    _ => serde_json::to_string(value).map_err(|_| "INPUT_INVALID")?,
                };
                encoded.append_pair(key, &encoded_value);
            }
            encoded.finish().into_bytes()
        };
        if body.len() > crate::MAX_JSON_SIZE {
            return Err("INPUT_INVALID");
        }
        let mut req = graph_request(
            self.mode,
            method,
            &format!("{target}{suffix}"),
            &self.token,
            Bytes::from(body),
        )?;
        let content_type = if messaging {
            "application/json"
        } else {
            "application/x-www-form-urlencoded"
        };
        req.headers_mut().insert(
            http::header::CONTENT_TYPE,
            http::HeaderValue::from_static(content_type),
        );
        Ok(req)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn mutations_have_pinned_paths_and_reject_path_injection() {
        let writer = WriterService::new(LoginMode::Instagram, "token".into()).with_authorization(
            vec![
                "instagram_business_basic".into(),
                "instagram_business_manage_messages".into(),
            ],
            vec![],
        );
        let cases = [
            (Operation::CreateMedia, "/media"),
            (Operation::PublishMedia, "/media_publish"),
            (Operation::ReplyComment, "/replies"),
            (Operation::HideComment, ""),
            (Operation::DeleteComment, ""),
            (Operation::SendMessage, "/messages"),
            (Operation::MessageProfile, "/messenger_profile"),
            (Operation::UpdateProductTags, "/product_tags"),
            (Operation::SubmitProductAppeal, "/product_appeal"),
        ];
        for (op, suffix) in cases {
            let payload = match op {
                Operation::MessageProfile => {
                    serde_json::json!({"ice_breakers": [{"question":"q", "payload":"p"}]})
                }
                Operation::UpdateProductTags => serde_json::json!({"tags": [{"product_id":"p"}]}),
                Operation::CreateMedia => {
                    serde_json::json!({"image_url":"https://example.com/image.jpg"})
                }
                Operation::PublishMedia => serde_json::json!({"creation_id":"1"}),
                Operation::ReplyComment => serde_json::json!({"message":"hi"}),
                Operation::SubmitProductAppeal => {
                    serde_json::json!({"product_id":"7", "reason":"review"})
                }
                Operation::SendMessage => {
                    serde_json::json!({"recipient":{"id":"1"},"message":{"text":"hi"}})
                }
                _ => serde_json::json!({}),
            };
            let request = writer.request(op, "123", payload).expect("valid request");
            assert_eq!(request.uri().path(), format!("/v26.0/123{suffix}"));
            assert!(writer.request(op, "../123", serde_json::json!({})).is_err());
        }
    }
    #[test]
    fn service_enforces_scopes_and_transforms_validated_product_tags() {
        let writer = WriterService::new(LoginMode::Instagram, "token".into());
        assert_eq!(
            writer
                .request(Operation::SendMessage, "123", serde_json::json!({}))
                .unwrap_err(),
            "PERMISSION_DENIED"
        );
        let writer = writer.with_authorization(
            vec![
                "instagram_business_basic".into(),
                "instagram_business_manage_messages".into(),
            ],
            vec![],
        );
        assert!(
            writer
                .request(
                    Operation::MessageProfile,
                    "123",
                    serde_json::json!({"items": []})
                )
                .is_err()
        );
        let req = writer
            .request(
                Operation::UpdateProductTags,
                "123",
                serde_json::json!({"tags": [{"product_id":"7"}]}),
            )
            .expect("tags");
        let body = std::str::from_utf8(req.body()).expect("utf8");
        assert!(body.starts_with("updated_tags="));
        assert!(!body.contains("access_token"));
    }
    #[test]
    fn added_operation_paths_and_authorization_are_explicit() {
        let writer = WriterService::new(LoginMode::Instagram, "token".into()).with_authorization(
            vec![
                "instagram_business_basic".into(),
                "instagram_business_manage_messages".into(),
                "instagram_business_manage_comments".into(),
            ],
            vec![],
        );
        for (op, path) in [
            (Operation::CreateResumableContainer, "media"),
            (Operation::ReplyMention, "mentions"),
            (Operation::PrivateReply, "messages"),
            (Operation::React, "messages"),
            (Operation::SenderAction, "messages"),
            (Operation::UploadAttachment, "message_attachments"),
            (Operation::UnhideComment, ""),
            (Operation::SetCommentsEnabled, ""),
        ] {
            let req = writer
                .request(
                    op,
                    "123",
                    match op {
                        Operation::SetCommentsEnabled => serde_json::json!({"comments":true}),
                        Operation::PrivateReply => serde_json::json!({"recipient":{"comment_id":"1"},"message":{"text":"hello"}}),
                        Operation::React => serde_json::json!({"recipient":{"id":"1"},"sender_action":"react", "message_reaction":{"message_id":"2","reaction":"love"}}),
                        Operation::SenderAction => serde_json::json!({"recipient":{"id":"1"},"sender_action":"typing_on"}),
                        Operation::UploadAttachment => serde_json::json!({"recipient":{"id":"1"},"message":{"attachment":{"type":"image","payload":{"url":"https://example.com/image"}}}}),
                        _ => serde_json::json!({}),
                    },
                )
                .expect("valid");
            let expected = if path.is_empty() {
                "/v26.0/123".to_owned()
            } else {
                format!("/v26.0/123/{path}")
            };
            assert_eq!(req.uri().path(), expected);
            if op == Operation::CreateResumableContainer {
                assert!(
                    std::str::from_utf8(req.body())
                        .expect("utf8")
                        .contains("upload_type=resumable")
                );
            }
        }
    }
    #[test]
    fn required_mutation_fields_are_validated_and_appeal_transformed() {
        let writer = WriterService::new(LoginMode::Instagram, "token".into());
        for op in [
            Operation::CreateMedia,
            Operation::PublishMedia,
            Operation::ReplyComment,
            Operation::SetCommentsEnabled,
            Operation::SubmitProductAppeal,
        ] {
            assert!(writer.request(op, "123", serde_json::json!({})).is_err());
        }
        assert!(
            writer
                .request(
                    Operation::CreateMedia,
                    "123",
                    serde_json::json!({"image_url":"http://example.com/x"})
                )
                .is_err()
        );
        assert!(writer.request(Operation::CreateMedia, "123", serde_json::json!({"image_url":"https://example.com/x", "video_url":"https://example.com/y"})).is_err());
        let request = writer
            .request(
                Operation::SubmitProductAppeal,
                "123",
                serde_json::json!({"product_id":"7","reason":"wrong+label"}),
            )
            .expect("appeal");
        let body = std::str::from_utf8(request.body()).expect("utf8");
        assert!(body.contains("appeal_reason=wrong%2Blabel"));
        assert!(!body.contains("&reason="));
    }
    #[test]
    fn messaging_requires_valid_recipient_content_and_feature() {
        let writer = WriterService::new(LoginMode::Instagram, "token".into()).with_authorization(
            vec![
                "instagram_business_basic".into(),
                "instagram_business_manage_messages".into(),
            ],
            vec![],
        );
        for bad in [
            serde_json::json!({}),
            serde_json::json!({"recipient":{"id":"../1"},"message":{"text":"hello"}}),
            serde_json::json!({"recipient":{"id":"1"},"message":{"text":" "}}),
            serde_json::json!({"recipient":{"id":"1"},"message":{"attachment":{"type":"image","payload":{"url":"http://example.com"}}}}),
        ] {
            assert!(writer.request(Operation::SendMessage, "123", bad).is_err());
        }
        assert!(writer.request(Operation::SendMessage, "123", serde_json::json!({"recipient":{"id":"1"},"message":{"attachment":{"type":"MEDIA_SHARE","payload":{"id":"2"}}}})).is_err());
    }
}

#[cfg(test)]
#[path = "service_wire.rs"]
mod service_wire;
