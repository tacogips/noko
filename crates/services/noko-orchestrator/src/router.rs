//! Bounded, topic-serialized routing turns.
use crate::{
    archetypes::RouteDecision,
    launcher::{CatalogEntry, StructuredTurn, TurnKind, TurnRunner},
    receipt::DroneCompletionReceipt,
};
use noko_tasks::TopicId;
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    sync::{Arc, Mutex, Weak},
    time::Duration,
};
use tokio::sync::Semaphore;

/// Routing fails closed when admission, execution, or output validation fails.
#[derive(Debug, thiserror::Error)]
pub enum RouterError {
    #[error("routing queue is full")]
    Full,
    #[error("routing queue is unavailable")]
    Unavailable,
    #[error("routing turn timed out")]
    Timeout,
    #[error("routing turn failed: {0}")]
    Turn(String),
    #[error("invalid routing decision: {0}")]
    InvalidDecision(String),
    #[error("invalid routing input: {0}")]
    InvalidInput(String),
}

/// Build the limited routing context from typed receipts, never drone output bodies.
pub fn build_route_input(
    instruction: &str,
    memory_prompt: &str,
    topic: &TopicId,
    receipts: &[DroneCompletionReceipt],
    catalog: &[CatalogEntry],
) -> Result<Value, RouterError> {
    if memory_prompt.len() > 16_000 {
        return Err(RouterError::InvalidInput(
            "memory prompt exceeds limit".into(),
        ));
    }
    let recent: Vec<_> = receipts
        .iter()
        .filter(|receipt| &receipt.topic == topic)
        .rev()
        .take(20)
        .cloned()
        .collect::<Vec<_>>()
        .into_iter()
        .rev()
        .collect();
    for receipt in &recent {
        receipt
            .to_bounded_json()
            .map_err(|e| RouterError::InvalidInput(e.to_string()))?;
    }
    let workflows: Vec<_> = catalog
        .iter()
        .take(200)
        .map(|entry| {
            json!({
                "id": entry.workflow_id, "tags": entry.tags, "description": entry.description,
            })
        })
        .collect();
    Ok(
        json!({ "instruction": instruction, "topic_memory": memory_prompt, "receipts": recent, "catalog": workflows }),
    )
}

/// A fixed-size admission queue with two concurrent turns and topic exclusion.
pub struct RoutingQueue {
    runner: Arc<dyn TurnRunner>,
    timeout: Duration,
    admission: Semaphore,
    concurrent: Semaphore,
    topics: Mutex<HashMap<TopicId, Weak<Semaphore>>>,
}
impl RoutingQueue {
    pub fn new(runner: Arc<dyn TurnRunner>, timeout: Duration) -> Self {
        Self {
            runner,
            timeout,
            admission: Semaphore::new(32),
            concurrent: Semaphore::new(2),
            topics: Mutex::new(HashMap::new()),
        }
    }

    pub async fn route(&self, topic: TopicId, input: Value) -> Result<RouteDecision, RouterError> {
        let _admission = self
            .admission
            .try_acquire()
            .map_err(|_| RouterError::Full)?;
        let topic_lock = {
            let mut topics = self.topics.lock().map_err(|_| RouterError::Unavailable)?;
            topics.retain(|_, value| value.strong_count() > 0);
            if let Some(existing) = topics.get(&topic).and_then(Weak::upgrade) {
                existing
            } else {
                let lock = Arc::new(Semaphore::new(1));
                topics.insert(topic.clone(), Arc::downgrade(&lock));
                lock
            }
        };
        let _topic = topic_lock
            .acquire()
            .await
            .map_err(|_| RouterError::Unavailable)?;
        let _concurrent = self
            .concurrent
            .acquire()
            .await
            .map_err(|_| RouterError::Unavailable)?;
        let turn = StructuredTurn {
            kind: TurnKind::Route,
            topic: topic.clone(),
            input: input.clone(),
            timeout: self.timeout,
        };
        let output = tokio::time::timeout(self.timeout, self.runner.run_structured(turn))
            .await
            .map_err(|_| RouterError::Timeout)?
            .map_err(|e| RouterError::Turn(e.to_string()))?;
        let decision: RouteDecision = serde_json::from_value(output)
            .map_err(|e| RouterError::InvalidDecision(e.to_string()))?;
        let receipts: Vec<DroneCompletionReceipt> = serde_json::from_value(
            input
                .get("receipts")
                .cloned()
                .ok_or_else(|| RouterError::InvalidInput("missing receipts".into()))?,
        )
        .map_err(|e| RouterError::InvalidInput(e.to_string()))?;
        if receipts.len() > 20
            || receipts.iter().any(|r| r.topic != topic)
            || decision
                .followup_of
                .iter()
                .any(|id| !receipts.iter().any(|r| r.drone_id == *id))
        {
            return Err(RouterError::InvalidDecision(
                "follow-up is not a receipt for this topic".into(),
            ));
        }
        Ok(decision)
    }
}
