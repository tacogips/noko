//! Slack payload conversion, independent of transport.
use crate::{ChatError, InboundMessage, OutboundReply, RejectReason};
use serde_json::{Value, json};

/// Maximum Slack text length in Unicode scalar values.
pub const TEXT_LIMIT: usize = 40000;

/// Builds a chat.postMessage body, rejecting oversized text.
pub fn send_payload(reply: &OutboundReply) -> Result<Value, RejectReason> {
    if reply.text.chars().count() > TEXT_LIMIT {
        return Err(RejectReason::TextTooLong);
    }
    let mut result = json!({"channel": reply.destination, "text": reply.text});
    if let Some(id) = &reply.reply_to {
        result["thread_ts"] = json!(id);
    }
    Ok(result)
}

fn timestamp(value: &str) -> Result<(u64, String), ChatError> {
    let (seconds, fraction) = value.split_once('.').ok_or(ChatError::InvalidResponse)?;
    if seconds.is_empty()
        || !seconds.bytes().all(|b| b.is_ascii_digit())
        || fraction.is_empty()
        || !fraction.bytes().all(|b| b.is_ascii_digit())
    {
        return Err(ChatError::InvalidResponse);
    }
    Ok((
        seconds.parse().map_err(|_| ChatError::InvalidResponse)?,
        fraction.trim_end_matches('0').to_owned(),
    ))
}

fn timestamp_ticks(value: &str) -> Option<u128> {
    let (seconds, fraction) = value.split_once('.')?;
    timestamp(value).ok()?;
    // Slack message timestamps have microsecond precision; floor the caller cursor.
    let mut micros = fraction.chars().take(6).collect::<String>();
    while micros.len() < 6 {
        micros.push('0');
    }
    Some(u128::from(seconds.parse::<u64>().ok()?) * 1_000_000 + micros.parse::<u128>().ok()?)
}

/// Converts a Slack history page, advancing beyond ignored non-user messages.
/// Bot messages are marked but not filtered: the composition root owns self filtering
/// because the history API does not identify the authenticated user.
pub fn parse_history(
    body: &Value,
    channel: &str,
    previous: Option<&str>,
) -> Result<(Vec<InboundMessage>, Option<String>), ChatError> {
    if body.get("ok").and_then(Value::as_bool) == Some(false) {
        return Err(ChatError::Platform(crate::PlatformError::from_body(body)));
    }
    if body.get("ok").and_then(Value::as_bool) != Some(true) {
        return Err(ChatError::InvalidResponse);
    }
    let entries = body
        .get("messages")
        .and_then(Value::as_array)
        .ok_or(ChatError::InvalidResponse)?;
    let mut highest = previous.map(timestamp).transpose()?;
    let mut cursor = previous.map(str::to_owned);
    let mut messages = Vec::new();
    for entry in entries {
        let Some(ts) = entry.get("ts").and_then(Value::as_str) else {
            continue;
        };
        let Ok(parsed) = timestamp(ts) else {
            continue;
        };
        if highest.as_ref().is_none_or(|old| parsed > *old) {
            highest = Some(parsed);
            cursor = Some(ts.into());
        }
        let Some(author) = entry.get("user").and_then(Value::as_str) else {
            continue;
        };
        let text = entry
            .get("text")
            .and_then(Value::as_str)
            .unwrap_or_default();
        let mentions = text
            .split("<@")
            .skip(1)
            .filter_map(|part| {
                part.split_once('>')
                    .map(|(id, _)| id.split('|').next().unwrap_or_default().to_owned())
            })
            .collect();
        messages.push(InboundMessage {
            platform: "slack".into(),
            channel: channel.into(),
            message_id: ts.into(),
            author_id: author.into(),
            author_is_bot: entry.get("bot_id").is_some()
                || entry.get("subtype").and_then(Value::as_str) == Some("bot_message"),
            text: text.into(),
            mentions,
            cursor: ts.into(),
        });
    }
    Ok((messages, cursor))
}

/// Slack channel polling and reply client.
pub struct Slack {
    transport: crate::http::Transport,
    channel: String,
}
impl Slack {
    /// Creates a channel client.
    pub fn new(
        base_url: &str,
        secret: crate::SecretString,
        channel: impl Into<String>,
    ) -> Result<Self, ChatError> {
        Ok(Self {
            transport: crate::http::Transport::new(base_url, secret)?,
            channel: channel.into(),
        })
    }
    /// Overrides the request timeout.
    #[must_use]
    pub fn with_timeout(mut self, timeout: std::time::Duration) -> Self {
        self.transport = self.transport.with_timeout(timeout);
        self
    }
    fn auth(&self) -> String {
        format!("Bearer {}", self.transport.secret())
    }
}
impl crate::ChatPoller for Slack {
    fn poll<'a>(&'a self, cursor: Option<&'a str>, limit: usize) -> crate::inbound::PollFuture<'a> {
        Box::pin(async move {
            if cursor.is_some_and(|c| timestamp(c).is_err()) {
                return Err(ChatError::InvalidCursor);
            }
            if limit == 0 {
                return Ok((Vec::new(), cursor.map(str::to_owned)));
            }
            let mut params = vec![
                ("channel", self.channel.clone()),
                ("limit", if cursor.is_none() { 1 } else { 200 }.to_string()),
                ("inclusive", "false".into()),
            ];
            if let Some(cursor) = cursor {
                params.push(("oldest", cursor.into()));
            }
            let mut messages = Vec::new();
            let mut high_water = cursor.map(str::to_owned);
            let mut seen = std::collections::HashSet::new();
            let mut page_cursor: Option<String> = None;
            let mut oldest_seen: Option<u128> = None;
            // A high-water timestamp is safe only after all older pages have been read.
            // Bound malformed or endless pagination and fail without advancing the cursor.
            for _ in 0..10 {
                let mut page_params = params.clone();
                if let Some(page_cursor) = &page_cursor {
                    page_params.push(("cursor", page_cursor.clone()));
                }
                let url = self.transport.url("conversations.history", &page_params)?;
                let body = self.transport.poll(url, Some(self.auth())).await?;
                if let Some(entries) = body.get("messages").and_then(Value::as_array) {
                    for entry in entries {
                        if let Some(ticks) = entry
                            .get("ts")
                            .and_then(Value::as_str)
                            .and_then(timestamp_ticks)
                        {
                            oldest_seen = Some(oldest_seen.map_or(ticks, |old| old.min(ticks)));
                        }
                    }
                }
                let (page, next_high_water) =
                    parse_history(&body, &self.channel, high_water.as_deref())?;
                if cursor.is_none() {
                    let watermark = next_high_water.unwrap_or_else(|| {
                        let now = std::time::SystemTime::now()
                            .duration_since(std::time::UNIX_EPOCH)
                            .unwrap_or_default();
                        format!("{}.{:06}", now.as_secs(), now.subsec_micros())
                    });
                    return Ok((Vec::new(), Some(watermark)));
                }
                messages.extend(page);
                messages.sort_by_cached_key(|message| {
                    timestamp(&message.cursor).expect("validated timestamp")
                });
                messages.truncate(limit);
                high_water = next_high_water;
                let next = body
                    .get("response_metadata")
                    .and_then(|metadata| metadata.get("next_cursor"))
                    .and_then(Value::as_str)
                    .unwrap_or_default();
                if next.is_empty() {
                    if body.get("has_more").and_then(Value::as_bool) == Some(true) {
                        return Err(ChatError::InvalidResponse);
                    }
                    // When there are more entries than fit, advance only through the
                    // oldest retained messages so later polls cannot skip history.
                    let next = if messages.len() == limit {
                        messages.last().map(|m| m.cursor.clone()).or(high_water)
                    } else {
                        high_water
                    };
                    return Ok((messages, next));
                }
                if !seen.insert(next.to_owned()) {
                    return Err(ChatError::InvalidResponse);
                }
                page_cursor = Some(next.to_owned());
            }
            let start = cursor
                .and_then(timestamp_ticks)
                .ok_or(ChatError::InvalidResponse)?;
            let mut low = start.saturating_add(1);
            let mut high = oldest_seen.ok_or(ChatError::InvalidResponse)?;
            // Narrow the time window instead of paging through an unbounded backlog.
            // Slack timestamps have microsecond precision, so the search is bounded.
            for _ in 0..128 {
                if low > high {
                    break;
                }
                let middle = low + (high - low) / 2;
                let mut window = params.clone();
                let exclusive_end = middle + 1;
                window.push((
                    "latest",
                    format!(
                        "{}.{:06}",
                        exclusive_end / 1_000_000,
                        exclusive_end % 1_000_000
                    ),
                ));
                let body = self
                    .transport
                    .poll(
                        self.transport.url("conversations.history", &window)?,
                        Some(self.auth()),
                    )
                    .await?;
                let (mut page, watermark) = parse_history(&body, &self.channel, cursor)?;
                let more = body.get("has_more").and_then(Value::as_bool) == Some(true)
                    || body
                        .get("response_metadata")
                        .and_then(|v| v.get("next_cursor"))
                        .and_then(Value::as_str)
                        .is_some_and(|v| !v.is_empty());
                if more {
                    if middle == 0 {
                        break;
                    }
                    high = middle - 1;
                } else if watermark.as_deref() == cursor {
                    low = middle + 1;
                } else {
                    page.sort_by_cached_key(|m| timestamp(&m.cursor).expect("validated timestamp"));
                    page.truncate(limit);
                    let next = if page.len() == limit {
                        page.last().map(|m| m.cursor.clone())
                    } else {
                        watermark
                    };
                    return Ok((page, next));
                }
            }
            Err(ChatError::InvalidResponse)
        })
    }
}
impl crate::ChatOutbound for Slack {
    fn send<'a>(
        &'a self,
        reply: &'a OutboundReply,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = crate::OutboundOutcome> + Send + 'a>>
    {
        Box::pin(async move {
            let Ok(url) = self.transport.url("chat.postMessage", &[]) else {
                return crate::OutboundOutcome::Rejected(RejectReason::Transport);
            };
            self.transport
                .send(url, Some(self.auth()), send_payload(reply), true)
                .await
        })
    }
}
