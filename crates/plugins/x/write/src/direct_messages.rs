//! Validated, single-request direct-message operations.
use crate::mutations::MutationRequest;
use noko_plugin_x_core::error::XErrorCode;
use serde_json::{Value, json};
use std::collections::BTreeMap;

#[derive(Debug)]
pub struct DirectMessageOperation {
    field: String,
    target: String,
    participants: Vec<String>,
    text: String,
}

pub fn supports(field: &str) -> bool {
    matches!(
        field,
        "createDirectMessage"
            | "createDirectMessageInConversation"
            | "createDirectMessageConversation"
            | "deleteDirectMessage"
    )
}

pub fn selection_allowed(field: &str, selection: &str) -> bool {
    if field == "deleteDirectMessage" {
        matches!(selection, "id" | "deleted")
    } else {
        matches!(
            selection,
            "id" | "eventType"
                | "text"
                | "createdAt"
                | "conversationId"
                | "senderId"
                | "participantIds"
                | "referencedPostIds"
                | "attachmentMediaKeys"
                | "attachmentCardIds"
        )
    }
}

fn identifier(value: &str, conversation: bool) -> bool {
    !value.is_empty()
        && value
            .bytes()
            .all(|b| b.is_ascii_digit() || (conversation && b == b'-'))
}

impl DirectMessageOperation {
    pub fn new(field: &str, mut args: BTreeMap<String, Value>) -> Result<Self, XErrorCode> {
        let invalid = || XErrorCode::ValidationError;
        if !supports(field) {
            return Err(invalid());
        }
        let key = match field {
            "createDirectMessage" => "participantId",
            "createDirectMessageInConversation" => "conversationId",
            "deleteDirectMessage" => "eventId",
            _ => "",
        };
        let target = if key.is_empty() {
            String::new()
        } else {
            let value = args
                .remove(key)
                .and_then(|v| v.as_str().map(str::to_owned))
                .ok_or_else(invalid)?;
            if !identifier(&value, key == "conversationId") {
                return Err(invalid());
            }
            value
        };
        let participants = if field == "createDirectMessageConversation" {
            let values = args
                .remove("participantIds")
                .and_then(|v| v.as_array().cloned())
                .ok_or_else(invalid)?;
            if !(2..=50).contains(&values.len()) {
                return Err(invalid());
            }
            values
                .into_iter()
                .map(|v| {
                    v.as_str()
                        .filter(|s| identifier(s, false))
                        .map(str::to_owned)
                        .ok_or_else(invalid)
                })
                .collect::<Result<Vec<_>, _>>()?
        } else {
            Vec::new()
        };
        let text = if field == "deleteDirectMessage" {
            String::new()
        } else {
            args.remove("text")
                .and_then(|v| {
                    v.as_str()
                        .filter(|s| !s.trim().is_empty())
                        .map(str::to_owned)
                })
                .ok_or_else(invalid)?
        };
        // Attachment upload requires multiple provider requests and is not supported here.
        if !args.is_empty() {
            return Err(invalid());
        }
        Ok(Self {
            field: field.into(),
            target,
            participants,
            text,
        })
    }

    pub fn request(&self) -> MutationRequest {
        let (method, path, body) = match self.field.as_str() {
            "createDirectMessage" => (
                "POST",
                format!("/2/dm_conversations/with/{}/messages", self.target),
                Some(json!({"text":self.text})),
            ),
            "createDirectMessageInConversation" => (
                "POST",
                format!("/2/dm_conversations/{}/messages", self.target),
                Some(json!({"text":self.text})),
            ),
            "createDirectMessageConversation" => (
                "POST",
                "/2/dm_conversations".into(),
                Some(
                    json!({"conversation_type":"Group","participant_ids":self.participants,"message":{"text":self.text}}),
                ),
            ),
            _ => ("DELETE", format!("/2/dm_events/{}", self.target), None),
        };
        MutationRequest { method, path, body }
    }

    pub fn project(&self, response: &Value) -> Result<Value, XErrorCode> {
        let data = response
            .get("data")
            .and_then(Value::as_object)
            .ok_or(XErrorCode::UpstreamFailure)?;
        if self.field == "deleteDirectMessage" {
            let deleted = data
                .get("deleted")
                .map_or(Some(true), Value::as_bool)
                .ok_or(XErrorCode::UpstreamFailure)?;
            let id = data
                .get("id")
                .map_or(Some(self.target.as_str()), Value::as_str)
                .ok_or(XErrorCode::UpstreamFailure)?;
            return Ok(json!({"id":id,"deleted":deleted}));
        }
        let id = data
            .get("id")
            .or_else(|| data.get("dm_event_id"))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .ok_or(XErrorCode::UpstreamFailure)?;
        let event_type = data
            .get("event_type")
            .map_or(Some("MessageCreate"), Value::as_str)
            .ok_or(XErrorCode::UpstreamFailure)?;
        let mut output = serde_json::Map::new();
        output.insert("id".into(), json!(id));
        output.insert("eventType".into(), json!(event_type));
        for (source, target) in [
            ("text", "text"),
            ("created_at", "createdAt"),
            ("dm_conversation_id", "conversationId"),
            ("sender_id", "senderId"),
        ] {
            let value = data.get(source).unwrap_or(&Value::Null);
            if !value.is_null() && !value.is_string() {
                return Err(XErrorCode::UpstreamFailure);
            }
            output.insert(target.into(), value.clone());
        }
        for (source, target) in [
            ("participant_ids", "participantIds"),
            ("referenced_tweets", "referencedPostIds"),
            ("media_keys", "attachmentMediaKeys"),
            ("card_ids", "attachmentCardIds"),
        ] {
            let value = if source == "media_keys" || source == "card_ids" {
                data.get("attachments").and_then(|v| v.get(source))
            } else {
                data.get(source)
            };
            let mapped = match value {
                None | Some(Value::Null) => Value::Null,
                Some(Value::Array(items)) if source == "referenced_tweets" => Value::Array(
                    items
                        .iter()
                        .map(|v| {
                            v.get("id")
                                .and_then(Value::as_str)
                                .map(|s| json!(s))
                                .ok_or(XErrorCode::UpstreamFailure)
                        })
                        .collect::<Result<Vec<_>, _>>()?,
                ),
                Some(Value::Array(items)) if items.iter().all(Value::is_string) => {
                    Value::Array(items.clone())
                }
                _ => return Err(XErrorCode::UpstreamFailure),
            };
            output.insert(target.into(), mapped);
        }
        Ok(Value::Object(output))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn canonical_requests_and_projection() {
        let args = BTreeMap::from([
            ("participantIds".into(), json!(["1", "2"])),
            ("text".into(), json!("hi")),
        ]);
        let group = DirectMessageOperation::new("createDirectMessageConversation", args).unwrap();
        assert_eq!(
            group.request().body.unwrap(),
            json!({"conversation_type":"Group","participant_ids":["1","2"],"message":{"text":"hi"}})
        );
        assert_eq!(
            group
                .project(&json!({"data":{"dm_event_id":"4","dm_conversation_id":"1-2"}}))
                .unwrap()["eventType"],
            "MessageCreate"
        );
        let delete = DirectMessageOperation::new(
            "deleteDirectMessage",
            BTreeMap::from([("eventId".into(), json!("9"))]),
        )
        .unwrap();
        assert_eq!(delete.request().path, "/2/dm_events/9");
        assert_eq!(
            delete.project(&json!({"data":{}})).unwrap(),
            json!({"id":"9","deleted":true})
        );
        assert!(
            DirectMessageOperation::new(
                "createDirectMessage",
                BTreeMap::from([
                    ("participantId".into(), json!("../1")),
                    ("text".into(), json!("hi"))
                ])
            )
            .is_err()
        );
    }
}
