//! Processing for records emitted by the confined webhook relay.
use std::collections::BTreeMap;

use serde::Deserialize;
use serde_json::Value;

use crate::{EventDispatcher, EventEnvelope, EventError, EventRule};

const MAX_RECORD_BYTES: usize = 9 * 1024 * 1024;

#[derive(Deserialize)]
struct Record {
    t: i64,
    #[serde(default)]
    fetched: bool,
    payload: Value,
}

/// Bounded source-scoped deduplication and dispatch of JSONL relay records.
pub struct WebhookyIngest {
    source_id: String,
    include_fetched: bool,
    recent: crate::dedupe::SeenSet,
    receipts: Option<std::sync::Arc<crate::receipts::ReceiptLog>>,
}

impl WebhookyIngest {
    pub fn new(source_id: String, include_fetched: bool) -> Self {
        Self {
            source_id,
            include_fetched,
            recent: crate::dedupe::SeenSet::default(),
            receipts: None,
        }
    }

    pub fn with_receipts(
        mut self,
        receipts: Option<std::sync::Arc<crate::receipts::ReceiptLog>>,
    ) -> Self {
        self.receipts = receipts;
        self
    }

    /// Attach durable deduplication and receipts under the event root.
    pub fn with_persistence(
        mut self,
        root: &std::path::Path,
        receipts: Option<std::sync::Arc<crate::receipts::ReceiptLog>>,
    ) -> Result<Self, EventError> {
        self.recent = crate::dedupe::SeenSet::open(root, &self.source_id, receipts.as_deref())?;
        self.receipts = receipts;
        Ok(self)
    }

    /// Process one bounded JSON record. Read-only operation never dispatches.
    pub async fn ingest(
        &mut self,
        line: &[u8],
        read_only: bool,
        rules: &[EventRule],
        dispatcher: &dyn EventDispatcher,
    ) -> Result<bool, EventError> {
        if line.len() > MAX_RECORD_BYTES {
            return Err(EventError::Invalid("webhooky record exceeds limit".into()));
        }
        let record: Record = serde_json::from_slice(line)?;
        if record.fetched && !self.include_fetched {
            return Ok(false);
        }
        let canonical = canonical_json(&record.payload)?;
        let mut hash = ring::digest::Context::new(&ring::digest::SHA256);
        hash.update(canonical.as_bytes());
        hash.update(b".");
        hash.update(record.t.to_string().as_bytes());
        use std::fmt::Write;
        let mut key = format!("{}:", self.source_id);
        for byte in hash.finish().as_ref() {
            let _ = write!(key, "{byte:02x}");
        }
        if !read_only {
            self.recent.prepare()?;
        }
        if self.recent.contains(&key) {
            return Ok(false);
        }
        let envelope = EventEnvelope {
            source_id: self.source_id.clone(),
            event_id: key.clone(),
            payload: record.payload,
            occurred_at: record.t,
        };
        crate::validate::validate_envelope(&envelope)
            .map_err(|error| EventError::Invalid(error.message))?;
        if read_only {
            self.recent.remember(key.clone());
        }
        let mut receipt_error = None;
        for rule in rules {
            let outcome = if read_only {
                dispatcher.suppressed();
                crate::DispatchOutcome::Skipped {
                    reason: "read-only mode".into(),
                }
            } else {
                dispatcher
                    .dispatch(&envelope, rule)
                    .await
                    .unwrap_or_else(|_| crate::DispatchOutcome::Failed {
                        reason: "webhooky event dispatch failed".into(),
                    })
            };
            if let Some(receipts) = &self.receipts
                && let Err(error) = receipts.append(&crate::EventReceipt {
                    receipt_id: dispatcher.receipt_id(&envelope, rule),
                    event_id: envelope.event_id.clone(),
                    envelope: envelope.clone(),
                    rule_id: rule.id.clone(),
                    outcome,
                })
            {
                receipt_error = Some(error);
            }
        }
        if !read_only {
            self.recent.insert(key)?;
        }
        if let Some(error) = receipt_error {
            return Err(error);
        }
        Ok(!read_only)
    }
}

fn canonical_json(value: &Value) -> Result<String, serde_json::Error> {
    match value {
        Value::Object(map) => {
            let sorted: BTreeMap<_, _> = map.iter().collect();
            let mut entries = Vec::with_capacity(sorted.len());
            for (key, value) in sorted {
                entries.push(format!(
                    "{}:{}",
                    serde_json::to_string(key)?,
                    canonical_json(value)?
                ));
            }
            Ok(format!("{{{}}}", entries.join(",")))
        }
        Value::Array(values) => {
            let values = values
                .iter()
                .map(canonical_json)
                .collect::<Result<Vec<_>, _>>()?;
            Ok(format!("[{}]", values.join(",")))
        }
        _ => serde_json::to_string(value),
    }
}
