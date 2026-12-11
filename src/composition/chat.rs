//! Composition of per-receipt chat reply authority.
#![allow(dead_code)] // Wired by the event-dispatch composition slice.
use std::{fmt, sync::Arc};

use noko_chat::{ChatOutbound, DiscordFilters, OutboundOutcome, OutboundReply, SecretString};
use noko_events::{EventEnvelope, EventRule, EventSourceSpec};
use noko_graphql::execution::TrustedInboundReply;
use noko_sandbox::EnvMap;
use noko_server::builtin_execution::{
    ChatReplyAuthority, OutboundConnector, OutboundMessage, OutboundResult,
};
use noko_session::AdapterFuture;

#[derive(Debug, thiserror::Error)]
#[error("chat reply configuration unavailable")]
pub(crate) struct ChatCompositionError;

enum Platform {
    Telegram(noko_chat::telegram::Telegram),
    Discord(noko_chat::discord::Discord),
    Slack(noko_chat::slack::Slack),
}

/// Transport bound to one trusted inbound receipt and destination.
pub(crate) struct ChatConnector {
    platform: Platform,
    receipt: String,
    destination: String,
    reply_to: String,
}

impl fmt::Debug for ChatConnector {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ChatConnector").finish_non_exhaustive()
    }
}

impl OutboundConnector for ChatConnector {
    fn send<'a>(&'a self, message: &'a OutboundMessage) -> AdapterFuture<'a, OutboundResult> {
        Box::pin(async move {
            if message.receipt != self.receipt || message.destination != self.destination {
                return Ok(OutboundResult::Rejected);
            }
            let reply = OutboundReply {
                destination: self.destination.clone(),
                reply_to: Some(self.reply_to.clone()),
                text: message.text.clone(),
            };
            let outcome = match &self.platform {
                Platform::Telegram(client) => client.send(&reply).await,
                Platform::Discord(client) => client.send(&reply).await,
                Platform::Slack(client) => client.send(&reply).await,
            };
            Ok(match outcome {
                OutboundOutcome::Delivered => OutboundResult::Delivered,
                OutboundOutcome::Rejected(_) => OutboundResult::Rejected,
                OutboundOutcome::Uncertain => OutboundResult::Uncertain,
            })
        })
    }
}

fn identifier(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 128
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
}

pub(crate) fn reply_authority(
    envelope: &EventEnvelope,
    rule: &EventRule,
    source: &EventSourceSpec,
    env: &EnvMap,
    owner: &str,
    receipt: &str,
) -> Result<Option<ChatReplyAuthority>, ChatCompositionError> {
    reply_authority_with_log(envelope, rule, source, env, owner, receipt, &mut |line| {
        eprintln!("{line}")
    })
}

fn reply_authority_with_log(
    envelope: &EventEnvelope,
    rule: &EventRule,
    source: &EventSourceSpec,
    env: &EnvMap,
    owner: &str,
    receipt: &str,
    log: &mut dyn FnMut(&str),
) -> Result<Option<ChatReplyAuthority>, ChatCompositionError> {
    let (kind, id, base_url, token_env) = match source {
        EventSourceSpec::Telegram {
            id,
            base_url,
            token_env,
            ..
        } => ("telegram", id, base_url, token_env),
        EventSourceSpec::Discord {
            id,
            base_url,
            token_env,
            ..
        } => ("discord", id, base_url, token_env),
        EventSourceSpec::Slack {
            id,
            base_url,
            token_env,
            ..
        } => ("slack", id, base_url, token_env),
        _ => return Ok(None),
    };
    if envelope.payload.get("platform").and_then(|v| v.as_str()) != Some(kind) {
        log("chat reply authority rejected: invalid or mismatched platform");
        return Ok(None);
    }
    let channel = envelope
        .payload
        .get("channel")
        .and_then(|v| v.as_str())
        .unwrap_or_default();
    let reply_to = envelope
        .payload
        .get("message_id")
        .and_then(|v| v.as_str())
        .unwrap_or_default();
    let capability = format!("{kind}.{id}");
    if ![
        id.as_str(),
        &rule.id,
        receipt,
        channel,
        reply_to,
        &capability,
    ]
    .into_iter()
    .all(identifier)
        || !(identifier(owner) || owner == super::execution::owner::local_owner().id())
        || envelope.source_id != *id
        || rule.source != *id
    {
        log("chat reply authority rejected: invalid or mismatched identifiers");
        return Ok(None);
    }
    let token = SecretString::new(env.get(token_env).cloned().ok_or(ChatCompositionError)?);
    let platform = match kind {
        "telegram" => Platform::Telegram(
            noko_chat::telegram::Telegram::new(base_url, token)
                .map_err(|_| ChatCompositionError)?,
        ),
        "discord" => Platform::Discord(
            noko_chat::discord::Discord::new(
                base_url,
                token,
                channel,
                DiscordFilters::new(false, false, false, None).map_err(|_| ChatCompositionError)?,
            )
            .map_err(|_| ChatCompositionError)?,
        ),
        "slack" => Platform::Slack(
            noko_chat::slack::Slack::new(base_url, token, channel)
                .map_err(|_| ChatCompositionError)?,
        ),
        _ => return Ok(None),
    };
    Ok(Some(ChatReplyAuthority {
        caller: owner.into(),
        tenant: id.clone(),
        scope: rule.id.clone(),
        receipt: receipt.into(),
        reply: TrustedInboundReply {
            destination: channel.into(),
            capability,
        },
        connector: Arc::new(ChatConnector {
            platform,
            receipt: receipt.into(),
            destination: channel.into(),
            reply_to: reply_to.into(),
        }),
    }))
}

#[cfg(test)]
mod tests;
