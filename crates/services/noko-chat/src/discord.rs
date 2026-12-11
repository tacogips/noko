//! Discord payload conversion, independent of transport.
use crate::{ChatError, DiscordFilters, InboundMessage, OutboundReply, RejectReason};
use serde_json::{Value, json};

/// Maximum Discord text length in Unicode scalar values.
pub const TEXT_LIMIT: usize = 2000;

fn snowflake(id: &str) -> bool {
    !id.is_empty() && id.bytes().all(|b| b.is_ascii_digit())
}

/// Builds a create-message body, rejecting oversized text.
pub fn send_payload(reply: &OutboundReply) -> Result<Value, RejectReason> {
    if reply.text.chars().count() > TEXT_LIMIT {
        return Err(RejectReason::TextTooLong);
    }
    if !snowflake(&reply.destination) {
        return Err(RejectReason::InvalidDestination);
    }
    if reply.reply_to.as_deref().is_some_and(|id| !snowflake(id)) {
        return Err(RejectReason::InvalidReplyId);
    }
    let mut result = json!({"content": reply.text});
    if let Some(id) = &reply.reply_to {
        result["message_reference"] = json!({"message_id": id});
    }
    Ok(result)
}

/// Converts a Discord message page, advancing beyond filtered messages.
pub fn parse_messages(
    body: &Value,
    channel: &str,
    previous: Option<&str>,
    filters: &DiscordFilters,
) -> Result<(Vec<InboundMessage>, Option<String>), ChatError> {
    filters.validate()?;
    let entries = body.as_array().ok_or(ChatError::InvalidResponse)?;
    let mut highest = previous
        .map(str::parse::<u64>)
        .transpose()
        .map_err(|_| ChatError::InvalidResponse)?
        .unwrap_or(0);
    let mut cursor = previous.map(str::to_owned);
    let mut messages = Vec::new();
    for entry in entries {
        let Some(id) = entry.get("id").and_then(Value::as_str) else {
            continue;
        };
        let Ok(numeric_id) = id.parse::<u64>() else {
            continue;
        };
        if numeric_id > highest {
            highest = numeric_id;
            cursor = Some(id.into());
        }
        let Some(author) = entry.get("author") else {
            continue;
        };
        let Some(author_id) = author.get("id").and_then(Value::as_str) else {
            continue;
        };
        let mentions = entry
            .get("mentions")
            .and_then(Value::as_array)
            .map(|xs| {
                xs.iter()
                    .filter_map(|x| x.get("id").and_then(Value::as_str).map(str::to_owned))
                    .collect()
            })
            .unwrap_or_default();
        let message = InboundMessage {
            platform: "discord".into(),
            channel: channel.into(),
            message_id: id.into(),
            author_id: author_id.into(),
            author_is_bot: author.get("bot").and_then(Value::as_bool).unwrap_or(false),
            text: entry
                .get("content")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .into(),
            mentions,
            cursor: id.into(),
        };
        if filters.accepts(&message) {
            messages.push(message);
        }
    }
    messages.sort_by_key(|m| m.cursor.parse::<u64>().unwrap_or_default());
    Ok((messages, cursor))
}

/// Discord channel polling and reply client.
pub struct Discord {
    transport: crate::http::Transport,
    channel: String,
    filters: DiscordFilters,
}
impl Discord {
    /// Creates a channel client.
    pub fn new(
        base_url: &str,
        secret: crate::SecretString,
        channel: impl Into<String>,
        filters: DiscordFilters,
    ) -> Result<Self, ChatError> {
        let channel = channel.into();
        if !snowflake(&channel) {
            return Err(ChatError::InvalidChannelId);
        }
        Ok(Self {
            transport: crate::http::Transport::new(base_url, secret)?,
            channel,
            filters,
        })
    }
    /// Overrides the request timeout.
    #[must_use]
    pub fn with_timeout(mut self, timeout: std::time::Duration) -> Self {
        self.transport = self.transport.with_timeout(timeout);
        self
    }
    fn auth(&self) -> String {
        format!("Bot {}", self.transport.secret())
    }
}
impl crate::ChatPoller for Discord {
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
            let mut params = vec![(
                "limit",
                if cursor.is_none() { 1 } else { limit.min(100) }.to_string(),
            )];
            if let Some(cursor) = cursor {
                params.push(("after", cursor.into()));
            }
            let url = self
                .transport
                .url(&format!("channels/{}/messages", self.channel), &params)?;
            let body = self.transport.poll(url, Some(self.auth())).await?;
            let (messages, next) = parse_messages(&body, &self.channel, cursor, &self.filters)?;
            if cursor.is_none() {
                Ok((Vec::new(), Some(next.unwrap_or_else(|| "0".into()))))
            } else {
                Ok((messages, next))
            }
        })
    }
}
impl crate::ChatOutbound for Discord {
    fn send<'a>(
        &'a self,
        reply: &'a OutboundReply,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = crate::OutboundOutcome> + Send + 'a>>
    {
        Box::pin(async move {
            let payload = match send_payload(reply) {
                Ok(payload) => payload,
                Err(error) => return crate::OutboundOutcome::Rejected(error),
            };
            let Ok(url) = self
                .transport
                .url(&format!("channels/{}/messages", reply.destination), &[])
            else {
                return crate::OutboundOutcome::Rejected(RejectReason::Transport);
            };
            self.transport
                .send(url, Some(self.auth()), Ok(payload), false)
                .await
        })
    }
}
