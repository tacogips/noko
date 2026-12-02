//! Serializable contracts shared with the composition root.
use crate::EventError;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{future::Future, pin::Pin};

pub type SourceId = String;
pub type EventId = String;
pub type RuleId = String;
pub type WorkflowRef = String;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct EventEnvelope {
    pub source_id: SourceId,
    pub event_id: EventId,
    pub payload: Value,
    pub occurred_at: i64,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct EventRule {
    pub id: RuleId,
    pub source: SourceId,
    pub workflow: WorkflowRef,
    pub input_template: Value,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "kebab-case")]
pub enum DispatchOutcome {
    Dispatched { session_id: String },
    Skipped { reason: String },
    Failed { reason: String },
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct EventReceipt {
    pub receipt_id: String,
    pub event_id: EventId,
    pub envelope: EventEnvelope,
    pub rule_id: RuleId,
    pub outcome: DispatchOutcome,
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "kebab-case")]
pub enum OverlapPolicy {
    #[default]
    Skip,
    Queue,
    CancelRunning,
    Concurrent,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(tag = "kind", rename_all = "kebab-case", deny_unknown_fields)]
pub enum EventSourceSpec {
    Cron {
        id: SourceId,
        schedule: String,
        #[serde(default)]
        paused: bool,
        #[serde(default, alias = "overlapPolicy")]
        overlap_policy: OverlapPolicy,
    },
    Webhook {
        id: SourceId,
        #[serde(
            default,
            alias = "overlapPolicy",
            skip_serializing_if = "Option::is_none"
        )]
        overlap_policy: Option<OverlapPolicy>,
    },
    Webhooky {
        id: SourceId,
        #[serde(alias = "fetchUuid")]
        fetch_uuid: String,
        #[serde(default = "webhooky_plugin")]
        plugin: Option<String>,
        #[serde(default = "webhooky_hook")]
        hook: Option<String>,
        #[serde(default = "webhooky_env")]
        env: Option<Vec<String>>,
        #[serde(default = "webhooky_network")]
        network: Option<bool>,
        #[serde(default)]
        include_fetched: bool,
        #[serde(
            default,
            alias = "overlapPolicy",
            skip_serializing_if = "Option::is_none"
        )]
        overlap_policy: Option<OverlapPolicy>,
    },
    #[serde(alias = "discord-gateway")]
    Discord {
        id: SourceId,
        #[serde(default)]
        base_url: String,
        #[serde(default)]
        token_env: String,
        #[serde(default)]
        channel: String,
        #[serde(default)]
        cursor_path: String,
        #[serde(default)]
        ignore_bots: bool,
        #[serde(default)]
        ignore_self: bool,
        #[serde(default)]
        require_mention: bool,
        #[serde(default)]
        bot_application_id: Option<String>,
        #[serde(
            default,
            alias = "overlapPolicy",
            skip_serializing_if = "Option::is_none"
        )]
        overlap_policy: Option<OverlapPolicy>,
    },
    FileChange {
        id: SourceId,
        path: String,
        #[serde(
            default,
            alias = "overlapPolicy",
            skip_serializing_if = "Option::is_none"
        )]
        overlap_policy: Option<OverlapPolicy>,
        #[serde(default)]
        paused: bool,
    },
    #[serde(alias = "slack-gateway")]
    Slack {
        id: SourceId,
        #[serde(default)]
        base_url: String,
        #[serde(default)]
        token_env: String,
        #[serde(default)]
        channel: String,
        #[serde(default)]
        cursor_path: String,
        #[serde(
            default,
            alias = "overlapPolicy",
            skip_serializing_if = "Option::is_none"
        )]
        overlap_policy: Option<OverlapPolicy>,
    },
    #[serde(alias = "telegram-gateway")]
    Telegram {
        id: SourceId,
        #[serde(default)]
        base_url: String,
        #[serde(default)]
        token_env: String,
        #[serde(default)]
        cursor_path: String,
        #[serde(
            default,
            alias = "overlapPolicy",
            skip_serializing_if = "Option::is_none"
        )]
        overlap_policy: Option<OverlapPolicy>,
    },
    Matrix {
        id: SourceId,
        #[serde(default)]
        base_url: String,
        #[serde(default)]
        token_env: String,
        #[serde(default)]
        cursor_path: String,
        #[serde(
            default,
            alias = "overlapPolicy",
            skip_serializing_if = "Option::is_none"
        )]
        overlap_policy: Option<OverlapPolicy>,
    },
    S3Repository {
        id: SourceId,
        #[serde(
            default,
            alias = "overlapPolicy",
            skip_serializing_if = "Option::is_none"
        )]
        overlap_policy: Option<OverlapPolicy>,
    },
    SequentialList {
        id: SourceId,
        #[serde(
            default,
            alias = "overlapPolicy",
            skip_serializing_if = "Option::is_none"
        )]
        overlap_policy: Option<OverlapPolicy>,
    },
    ChatSdk {
        id: SourceId,
        #[serde(
            default,
            alias = "overlapPolicy",
            skip_serializing_if = "Option::is_none"
        )]
        overlap_policy: Option<OverlapPolicy>,
    },
    Custom {
        id: SourceId,
        #[serde(
            default,
            alias = "overlapPolicy",
            skip_serializing_if = "Option::is_none"
        )]
        overlap_policy: Option<OverlapPolicy>,
    },
}
impl EventSourceSpec {
    pub fn id(&self) -> &str {
        match self {
            Self::Cron { id, .. }
            | Self::Webhook { id, .. }
            | Self::Webhooky { id, .. }
            | Self::Discord { id, .. }
            | Self::FileChange { id, .. }
            | Self::Slack { id, .. }
            | Self::Telegram { id, .. }
            | Self::Matrix { id, .. }
            | Self::S3Repository { id, .. }
            | Self::SequentialList { id, .. }
            | Self::ChatSdk { id, .. }
            | Self::Custom { id, .. } => id,
        }
    }
    pub fn non_cron_overlap_policy(&self) -> Option<OverlapPolicy> {
        match self {
            Self::Cron { .. } => None,
            Self::Webhook { overlap_policy, .. }
            | Self::Webhooky { overlap_policy, .. }
            | Self::Discord { overlap_policy, .. }
            | Self::FileChange { overlap_policy, .. }
            | Self::Slack { overlap_policy, .. }
            | Self::Telegram { overlap_policy, .. }
            | Self::Matrix { overlap_policy, .. }
            | Self::S3Repository { overlap_policy, .. }
            | Self::SequentialList { overlap_policy, .. }
            | Self::ChatSdk { overlap_policy, .. }
            | Self::Custom { overlap_policy, .. } => *overlap_policy,
        }
    }
    pub fn paused(&self) -> bool {
        matches!(
            self,
            Self::Cron { paused: true, .. } | Self::FileChange { paused: true, .. }
        )
    }
}
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct EventConfig {
    #[serde(default)]
    pub event_root: Option<std::path::PathBuf>,
    #[serde(default)]
    pub read_only: bool,
    pub sources: Vec<EventSourceSpec>,
    pub rules: Vec<EventRule>,
    #[serde(default)]
    pub env_names: Vec<String>,
}
pub type DispatchFuture<'a> =
    Pin<Box<dyn Future<Output = Result<DispatchOutcome, EventError>> + Send + 'a>>;
pub trait EventDispatcher: Send + Sync {
    /// Identifier persisted alongside the event's dispatch outcome.
    fn receipt_id(&self, _envelope: &EventEnvelope, _rule: &EventRule) -> String {
        uuid::Uuid::now_v7().to_string()
    }
    /// Observe an event suppressed before dispatch.
    fn suppressed(&self) {}
    /// Update host-owned event source credentials, including explicit removals.
    fn set_environment(&self, _values: &std::collections::BTreeMap<String, Option<String>>) {}
    fn dispatch<'a>(
        &'a self,
        envelope: &'a EventEnvelope,
        rule: &'a EventRule,
    ) -> DispatchFuture<'a>;
}

fn webhooky_plugin() -> Option<String> {
    Some("webhooky".into())
}
fn webhooky_hook() -> Option<String> {
    Some("relay".into())
}
fn webhooky_env() -> Option<Vec<String>> {
    Some(
        [
            "WEBHOOKY_BASE_URL",
            "WEBHOOKY_API_KEY",
            "WEBHOOKY_API_SECRET",
        ]
        .into_iter()
        .map(str::to_owned)
        .collect(),
    )
}
fn webhooky_network() -> Option<bool> {
    Some(true)
}
