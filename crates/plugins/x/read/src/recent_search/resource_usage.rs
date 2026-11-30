//! Bounded resource observations from the upstream response.

use std::fmt::Write as _;

use http::StatusCode;
use noko_clock::Clock;
use ring::digest::{Context, SHA256};
use serde::{Deserialize, Serialize};
use serde_json::Value;

const MAX_RESOURCES: usize = 100_000;
const MAX_ID_BYTES: usize = 256;

/// A supported kind of resource returned by an X read.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ResourceKind {
    Post,
    User,
    Media,
}

impl ResourceKind {
    fn name(self) -> &'static str {
        match self {
            Self::Post => "post",
            Self::User => "user",
            Self::Media => "media",
        }
    }

    fn id_field(self) -> &'static str {
        match self {
            Self::Post | Self::User => "id",
            Self::Media => "media_key",
        }
    }
}

/// One observation. Duplicate resources remain visible for caller deduplication.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ObservedResource {
    pub kind: ResourceKind,
    pub id_hash: String,
    pub utc_day: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
enum Basis {
    UpstreamResponse,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
enum BillingStatus {
    NotReported,
}

/// HTTP response and resource observations with billing status left unreported.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ResourceUsage {
    version: u8,
    basis: Basis,
    billing_status: BillingStatus,
    pub http_responses: u8,
    pub successful_responses: u8,
    pub unclassified_resources: usize,
    pub resources: Vec<ObservedResource>,
}

impl ResourceUsage {
    /// Record an entered request whose upstream resources could not be classified.
    #[must_use]
    pub fn unclassified(status: Option<StatusCode>) -> Self {
        Self {
            version: 1,
            basis: Basis::UpstreamResponse,
            billing_status: BillingStatus::NotReported,
            http_responses: u8::from(status.is_some()),
            successful_responses: u8::from(status.is_some_and(|status| status.is_success())),
            unclassified_resources: 1,
            resources: Vec::new(),
        }
    }

    pub(crate) fn valid_for_storage(&self) -> bool {
        self.version == 1
            && self.successful_responses <= self.http_responses
            && self.unclassified_resources <= 1_000_000
            && self.resources.len() <= MAX_RESOURCES
            && self.resources.iter().all(|resource| {
                Self::valid_hash(&resource.id_hash)
                    && resource.utc_day.len() == 10
                    && resource.utc_day.bytes().enumerate().all(|(index, byte)| {
                        if matches!(index, 4 | 7) {
                            byte == b'-'
                        } else {
                            byte.is_ascii_digit()
                        }
                    })
                    && chrono::NaiveDate::parse_from_str(&resource.utc_day, "%Y-%m-%d").is_ok()
            })
    }

    pub(crate) fn valid_hash(hash: &str) -> bool {
        hash.len() == 64
            && hash
                .bytes()
                .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
    }

    pub(super) fn append(&mut self, mut other: Self) {
        self.http_responses += other.http_responses;
        self.successful_responses += other.successful_responses;
        self.unclassified_resources += other.unclassified_resources;
        let keep = (MAX_RESOURCES - self.resources.len()).min(other.resources.len());
        self.unclassified_resources += other.resources.len() - keep;
        other.resources.truncate(keep);
        self.resources.append(&mut other.resources);
    }

    pub(super) fn record_decoded(
        &mut self,
        payload: &Value,
        clock: &dyn Clock,
        kind: ResourceKind,
    ) {
        if self.successful_responses == 0 {
            self.unclassified_resources = usize::from(payload.is_null());
            return;
        }
        let Some(object) = payload.as_object() else {
            return;
        };
        self.unclassified_resources = 0;
        let day = clock.now().format("%Y-%m-%d").to_string();
        self.record_rows(object.get("data"), kind, &day);
        if let Some(includes) = object.get("includes") {
            match includes {
                Value::Object(includes) => {
                    self.record_rows(includes.get("tweets"), ResourceKind::Post, &day);
                    self.record_rows(includes.get("posts"), ResourceKind::Post, &day);
                    self.record_rows(includes.get("users"), ResourceKind::User, &day);
                    self.record_rows(includes.get("media"), ResourceKind::Media, &day);
                }
                Value::Null => {}
                _ => self.unclassified_resources += 1,
            }
        }
    }

    fn record_rows(&mut self, value: Option<&Value>, kind: ResourceKind, day: &str) {
        match value {
            Some(Value::Array(rows)) => {
                for row in rows {
                    self.record_row(row, kind, day);
                }
            }
            Some(row @ Value::Object(_)) => self.record_row(row, kind, day),
            None | Some(Value::Null) => {}
            Some(_) => self.unclassified_resources += 1,
        }
    }

    fn record_row(&mut self, row: &Value, kind: ResourceKind, day: &str) {
        let Some(id) = row
            .get(kind.id_field())
            .and_then(Value::as_str)
            .filter(|id| !id.is_empty() && id.len() <= MAX_ID_BYTES)
        else {
            self.unclassified_resources += 1;
            return;
        };
        if self.resources.len() >= MAX_RESOURCES {
            self.unclassified_resources += 1;
            return;
        }

        let mut context = Context::new(&SHA256);
        context.update(kind.name().as_bytes());
        context.update(b":");
        context.update(id.as_bytes());
        let mut id_hash = String::with_capacity(64);
        for byte in context.finish().as_ref() {
            let _ = write!(id_hash, "{byte:02x}");
        }
        self.resources.push(ObservedResource {
            kind,
            id_hash,
            utc_day: day.to_owned(),
        });
    }
}
