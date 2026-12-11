use super::{MatrixDelivery, RemoteError};
use chrono::{DateTime, Duration, Utc};
use noko_specialist::{
    delivery::OutboxHead,
    store::{SpecialistError, SqliteSpecialistStore},
};
use std::{future::Future, pin::Pin};

pub(crate) trait TrackerTransport: Send + Sync {
    fn deliver<'a>(
        &'a self,
        event: &'a OutboxHead,
    ) -> Pin<Box<dyn Future<Output = Result<String, RemoteError>> + Send + 'a>>;
    fn reconcile<'a>(
        &'a self,
        event: &'a OutboxHead,
    ) -> Pin<Box<dyn Future<Output = Result<Option<String>, RemoteError>> + Send + 'a>>;
}
pub(crate) struct DeliveryWorker<'a> {
    pub store: &'a SqliteSpecialistStore<'a>,
    pub matrix: Option<MatrixDelivery<'a>>,
    pub tracker: Option<&'a dyn TrackerTransport>,
}
impl DeliveryWorker<'_> {
    pub async fn deliver_pending(&self, now: DateTime<Utc>) -> Result<usize, SpecialistError> {
        let mut count = 0;
        for head in self.store.list_pending(now)? {
            // Other producers can create local outbox records without a Matrix
            // recipient. Leave those records untouched for their own consumer.
            if head.destination != "tracker"
                && (head.account_id.is_none() || head.room_id.is_none())
            {
                continue;
            }
            if head.destination == "tracker" && self.tracker.is_none() {
                continue;
            }
            if head.destination != "tracker" && self.matrix.is_none() {
                continue;
            }
            let Some(generation) =
                self.store
                    .begin_delivery(&head, now, now + Duration::minutes(5))?
            else {
                continue;
            };
            let outcome = if head.destination == "tracker" {
                match self.tracker {
                    Some(tracker) => tracker.deliver(&head).await,
                    None => Err(RemoteError::Permanent),
                }
            } else {
                // Ingested tasks use their principal hash as the destination; the
                // persisted recipient metadata identifies their Matrix route.
                match (&self.matrix, &head.account_id, &head.room_id) {
                    (Some(matrix), Some(account), Some(room))
                        if account == &matrix.auth.account_id && room == &matrix.auth.room_id =>
                    {
                        matrix
                            .deliver(
                                &head.event_id,
                                &lifecycle_message(&head),
                                room,
                                head.thread_id
                                    .as_deref()
                                    .filter(|thread| !thread.is_empty()),
                            )
                            .await
                    }
                    _ => Err(RemoteError::Permanent),
                }
            };
            match outcome {
                Ok(receipt) => {
                    let result = self.store.immediate(|tx| {
                        if head.destination == "tracker" && head.operation == "ownership" {
                            noko_specialist::transport_store::map_tracker_task_tx(
                                tx,
                                &head.task_id,
                                &receipt,
                            )?;
                        }
                        noko_specialist::delivery::complete_delivery_with_receipt_tx(
                            tx, head.seq, generation, &receipt,
                        )
                    });
                    match result {
                        Ok(()) => {}
                        Err(SpecialistError::Conflict(_)) => {
                            if !self.store.mark_uncertain(head.seq, generation)? {
                                return Err(SpecialistError::DeliveryFence);
                            }
                        }
                        Err(error) => return Err(error),
                    }
                }
                Err(RemoteError::Uncertain) => {
                    if !self.store.mark_uncertain(head.seq, generation)? {
                        return Err(SpecialistError::DeliveryFence);
                    }
                }
                Err(RemoteError::Permanent) => {
                    if !self.store.fail_delivery(head.seq, generation, now, None)? {
                        return Err(SpecialistError::DeliveryFence);
                    }
                }
                Err(RemoteError::Retryable(delay)) => {
                    if !self.store.fail_delivery(
                        head.seq,
                        generation,
                        now,
                        Some(delay.unwrap_or(1).min(60) as i64),
                    )? {
                        return Err(SpecialistError::DeliveryFence);
                    }
                }
            }
            count += 1;
        }
        Ok(count)
    }
    pub async fn reconcile_uncertain(&self) -> Result<usize, SpecialistError> {
        let mut count = 0;
        if let Some(tracker) = self.tracker {
            for head in self
                .store
                .list_uncertain()?
                .into_iter()
                .filter(|h| h.destination == "tracker")
            {
                if let Ok(Some(receipt)) = tracker.reconcile(&head).await {
                    let result = self.store.immediate(|tx| {
                        if head.operation == "ownership" {
                            noko_specialist::transport_store::map_tracker_task_tx(
                                tx,
                                &head.task_id,
                                &receipt,
                            )?;
                        }
                        noko_specialist::delivery::reconcile_delivery_tx(
                            tx,
                            &head.event_id,
                            head.generation,
                            &receipt,
                        )
                    });
                    match result {
                        Ok(()) => count += 1,
                        Err(SpecialistError::Conflict(_)) => {}
                        Err(error) => return Err(error),
                    }
                }
            }
        }
        Ok(count)
    }
}

fn lifecycle_message(head: &OutboxHead) -> String {
    let Ok(payload) = serde_json::from_str::<serde_json::Value>(&head.payload) else {
        return head.payload.clone();
    };
    if let Some(message) = payload.get("message").and_then(serde_json::Value::as_str) {
        return message.to_owned();
    }
    let Some(state) = payload.get("state").and_then(serde_json::Value::as_str) else {
        return head.payload.clone();
    };
    if head.operation == "ownership"
        && let Some(owner) = payload.get("owner").and_then(serde_json::Value::as_str)
    {
        return format!("task {} is owned by {} and {}", head.task_id, owner, state);
    }
    format!("task {} is {}", head.task_id, state)
}

#[cfg(test)]
#[path = "worker_tests.rs"]
mod tests;
