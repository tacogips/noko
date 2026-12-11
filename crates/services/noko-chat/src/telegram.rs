//! Telegram payload conversion, independent of transport.
use crate::{ChatError, InboundMessage, OutboundReply, RejectReason};
use serde_json::{Value, json};

/// Maximum Telegram text length in Unicode scalar values.
pub const TEXT_LIMIT: usize = 4096;

/// Builds a sendMessage body, rejecting oversized text.
pub fn send_payload(reply: &OutboundReply) -> Result<Value, RejectReason> {
    if reply.text.chars().count() > TEXT_LIMIT {
        return Err(RejectReason::TextTooLong);
    }
    let mut result = json!({"chat_id": reply.destination, "text": reply.text});
    if let Some(id) = &reply.reply_to {
        result["reply_to_message_id"] = json!(
            id.parse::<i64>()
                .map_err(|_| RejectReason::InvalidReplyId)?
        );
    }
    Ok(result)
}

/// Converts a getUpdates response and advances past every update, including ignored updates.
pub fn parse_updates(
    body: &Value,
    previous: Option<&str>,
) -> Result<(Vec<InboundMessage>, Option<String>), ChatError> {
    if body.get("ok").and_then(Value::as_bool) == Some(false) {
        return Err(ChatError::Platform(crate::PlatformError::from_body(body)));
    }
    if body.get("ok").and_then(Value::as_bool) != Some(true) {
        return Err(ChatError::InvalidResponse);
    }
    let updates = body
        .get("result")
        .and_then(Value::as_array)
        .ok_or(ChatError::InvalidResponse)?;
    let mut cursor = previous.map(str::to_owned);
    let mut highest = previous
        .map(str::parse::<u64>)
        .transpose()
        .map_err(|_| ChatError::InvalidResponse)?
        .unwrap_or(0);
    let mut messages = Vec::new();
    for update in updates {
        let Some(id) = update.get("update_id").and_then(Value::as_u64) else {
            continue;
        };
        let Some(next) = id.checked_add(1) else {
            continue;
        };
        if next > highest {
            highest = next;
            cursor = Some(next.to_string());
        }
        let Some(msg) = update.get("message") else {
            continue;
        };
        let Some(text) = msg.get("text").and_then(Value::as_str) else {
            continue;
        };
        let Some(author) = msg.get("from") else {
            continue;
        };
        let field =
            |v: &Value, name: &str| v.get(name).and_then(Value::as_i64).map(|x| x.to_string());
        let (Some(channel), Some(message_id), Some(author_id)) = (
            msg.get("chat").and_then(|v| field(v, "id")),
            field(msg, "message_id"),
            field(author, "id"),
        ) else {
            continue;
        };
        // Telegram offsets and lengths are UTF-16 code units, not byte indices.
        let utf16: Vec<u16> = text.encode_utf16().collect();
        let mentions = msg
            .get("entities")
            .and_then(Value::as_array)
            .map(|entities| {
                entities
                    .iter()
                    .filter_map(|entity| match entity.get("type").and_then(Value::as_str)? {
                        "text_mention" => entity
                            .get("user")?
                            .get("id")?
                            .as_i64()
                            .map(|id| id.to_string()),
                        "mention" => {
                            let start = usize::try_from(entity.get("offset")?.as_u64()?).ok()?;
                            let len = usize::try_from(entity.get("length")?.as_u64()?).ok()?;
                            String::from_utf16(utf16.get(start..start.checked_add(len)?)?).ok()
                        }
                        _ => None,
                    })
                    .collect()
            })
            .unwrap_or_default();
        messages.push(InboundMessage {
            platform: "telegram".into(),
            channel,
            message_id,
            author_id,
            author_is_bot: author
                .get("is_bot")
                .and_then(Value::as_bool)
                .unwrap_or(false),
            text: text.into(),
            mentions,
            cursor: next.to_string(),
        });
    }
    messages.sort_by_key(|m| m.cursor.parse::<u64>().unwrap_or_default());
    Ok((messages, cursor))
}

/// Telegram polling and reply client.
pub struct Telegram {
    transport: crate::http::Transport,
}
impl Telegram {
    /// Creates a client using a composition-root supplied base URL and credential.
    pub fn new(base_url: &str, secret: crate::SecretString) -> Result<Self, ChatError> {
        let token = secret.expose_secret();
        let valid = token.split_once(':').is_some_and(|(id, key)| {
            !id.is_empty()
                && id.bytes().all(|b| b.is_ascii_digit())
                && !key.is_empty()
                && key
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
        });
        if !valid {
            return Err(ChatError::InvalidToken);
        }
        Ok(Self {
            transport: crate::http::Transport::new(base_url, secret)?,
        })
    }
    /// Overrides the request timeout.
    #[must_use]
    pub fn with_timeout(mut self, timeout: std::time::Duration) -> Self {
        self.transport = self.transport.with_timeout(timeout);
        self
    }
    fn endpoint(&self, method: &str, params: &[(&str, String)]) -> Result<url::Url, ChatError> {
        self.transport
            .url(&format!("bot{}/{method}", self.transport.secret()), params)
    }
}
impl crate::ChatPoller for Telegram {
    fn poll<'a>(&'a self, cursor: Option<&'a str>, limit: usize) -> crate::inbound::PollFuture<'a> {
        Box::pin(async move {
            if cursor.is_some_and(|c| {
                c.is_empty() || !c.bytes().all(|b| b.is_ascii_digit()) || c.parse::<u64>().is_err()
            }) {
                return Err(ChatError::InvalidCursor);
            }
            if limit == 0 {
                return Ok((Vec::new(), cursor.map(str::to_owned)));
            }
            let mut params = vec![
                (
                    "limit",
                    if cursor.is_none() { 1 } else { limit.min(100) }.to_string(),
                ),
                (
                    "timeout",
                    if cursor.is_none() {
                        0
                    } else {
                        self.transport.timeout().as_secs().saturating_sub(1).min(25)
                    }
                    .to_string(),
                ),
            ];
            params.push(("offset", cursor.unwrap_or("-1").into()));
            let body = self
                .transport
                .poll(self.endpoint("getUpdates", &params)?, None)
                .await?;
            let (messages, next) = parse_updates(&body, cursor)?;
            if cursor.is_none() {
                Ok((Vec::new(), Some(next.unwrap_or_else(|| "0".into()))))
            } else {
                Ok((messages, next))
            }
        })
    }
}
impl crate::ChatOutbound for Telegram {
    fn send<'a>(
        &'a self,
        reply: &'a OutboundReply,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = crate::OutboundOutcome> + Send + 'a>>
    {
        Box::pin(async move {
            let Ok(url) = self.endpoint("sendMessage", &[]) else {
                return crate::OutboundOutcome::Rejected(RejectReason::Transport);
            };
            self.transport
                .send(url, None, send_payload(reply), true)
                .await
        })
    }
}
