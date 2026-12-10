//! Polling adapter for normalized Telegram, Discord and Slack messages.
use crate::{EventDispatcher, EventEnvelope, EventError, EventRule, validate::validate_envelope};
use noko_chat::{ChatPoller, DiscordFilters};
use std::{path::Path, sync::Arc};

/// State for a single chat source. The cursor advances only after dispatch settles.
pub struct ChatSource<P> {
    source_id: String,
    poller: P,
    cursor: Option<String>,
    seen: crate::dedupe::SeenSet,
    filters: Option<DiscordFilters>,
    persistence: Option<(
        crate::cursors::CursorStore,
        String,
        Option<Arc<crate::receipts::ReceiptLog>>,
    )>,
}

impl<P: ChatPoller> ChatSource<P> {
    pub fn new(source_id: String, poller: P, filters: Option<DiscordFilters>) -> Self {
        Self {
            source_id,
            poller,
            cursor: None,
            seen: crate::dedupe::SeenSet::default(),
            filters,
            persistence: None,
        }
    }

    /// Attach a root-confined cursor and receipt log, loading the last committed cursor.
    pub fn with_persistence(
        mut self,
        root: &Path,
        path: &str,
        receipts: Option<Arc<crate::receipts::ReceiptLog>>,
    ) -> Result<Self, EventError> {
        self.seen = crate::dedupe::SeenSet::open(root, &self.source_id, receipts.as_deref())?;
        let store = crate::cursors::CursorStore::open(root)?;
        match store.read(path) {
            Ok(bytes) => {
                self.cursor = Some(
                    String::from_utf8(bytes)
                        .map_err(|_| EventError::Invalid("invalid chat cursor".into()))?,
                )
            }
            Err(EventError::Filesystem(noko_fsafe::FsafeError::Io { source, .. }))
                if source.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
        self.persistence = Some((store, path.to_owned(), receipts));
        Ok(self)
    }

    pub fn cursor(&self) -> Option<&str> {
        self.cursor.as_deref()
    }

    /// Poll and settle every message before advancing the source cursor.
    pub async fn poll_once(
        &mut self,
        rules: &[EventRule],
        dispatcher: &dyn EventDispatcher,
        read_only: bool,
    ) -> Result<(), EventError> {
        if !read_only {
            self.seen.prepare()?;
        }
        let (messages, next) = self
            .poller
            .poll(self.cursor.as_deref(), 100)
            .await
            .map_err(|_| EventError::Invalid("chat polling failed".into()))?;
        let mut insert_error = None;
        for message in messages {
            if self
                .filters
                .as_ref()
                .is_some_and(|filters| !filters.accepts(&message))
            {
                continue;
            }
            let event_id = format!("{}:{}", self.source_id, message.message_id);
            if self.seen.contains(&event_id) {
                continue;
            }
            let envelope = EventEnvelope {
                source_id: self.source_id.clone(),
                event_id: event_id.clone(),
                payload: serde_json::json!({"platform": message.platform, "channel": message.channel, "message_id": message.message_id, "author_id": message.author_id, "author_is_bot": message.author_is_bot, "text": message.text, "mentions": message.mentions}),
                occurred_at: chrono::Utc::now().timestamp(),
            };
            if let Err(error) = validate_envelope(&envelope) {
                eprintln!("invalid chat event: {}", error.message);
                continue;
            }
            if read_only {
                for _ in rules {
                    dispatcher.suppressed();
                }
            } else {
                for rule in rules {
                    let outcome = dispatcher
                        .dispatch(&envelope, rule)
                        .await
                        .unwrap_or_else(|_| crate::DispatchOutcome::Failed {
                            reason: "chat event dispatch failed".into(),
                        });
                    if let Some((_, _, Some(receipts))) = &self.persistence
                        && let Err(error) = receipts.append(&crate::EventReceipt {
                            receipt_id: dispatcher.receipt_id(&envelope, rule),
                            event_id: event_id.clone(),
                            envelope: envelope.clone(),
                            rule_id: rule.id.clone(),
                            outcome,
                        })
                    {
                        eprintln!("chat receipt recording failed: {error}");
                    }
                }
                if let Err(error) = self.seen.insert(event_id) {
                    insert_error.get_or_insert(error);
                }
            }
        }
        if let Some(error) = insert_error {
            return Err(error);
        }
        if !read_only && let Some(next) = next {
            if let Some((store, path, _)) = &self.persistence {
                store.write(path, next.as_bytes())?;
            }
            self.cursor = Some(next);
        }
        Ok(())
    }
}
