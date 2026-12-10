//! Windowed, prioritized aggregation of drone alerts.
use crate::ids::DroneId;
use std::{collections::VecDeque, future::pending, time::Duration};
use tokio::{sync::mpsc, time::Instant};

/// An alert emitted by a drone supervisor.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Alert {
    pub drone_id: DroneId,
    pub kind: AlertKind,
}

/// Alert categories in notification priority order.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum AlertKind {
    PermissionRequested,
    QuestionRequested,
    StallExhausted,
    HardTimeout,
    QuotaExhausted,
    NodeDisconnected,
}

/// Collects alerts into bounded batches over fixed windows.
#[derive(Debug, Clone)]
pub struct AlertCoalescer {
    window: Duration,
    max_batch: usize,
}

impl Default for AlertCoalescer {
    fn default() -> Self {
        Self {
            window: Duration::from_secs(5),
            max_batch: 50,
        }
    }
}

impl AlertCoalescer {
    /// Runs until the input closes and all batches are delivered, or the recipient closes.
    /// A full batch is queued immediately without changing the window boundary.
    pub async fn run(&self, mut input: mpsc::Receiver<Alert>, output: mpsc::Sender<Vec<Alert>>) {
        let mut deadline = None;
        let mut batch = Vec::new();
        let mut ready = VecDeque::new();
        let mut input_open = true;
        while input_open || !ready.is_empty() {
            tokio::select! {
                biased;
                () = wait_deadline(deadline), if deadline.is_some() => {
                    queue_batch(&mut ready, &mut batch);
                    deadline = None;
                }
                permit = output.reserve(), if !ready.is_empty() => {
                    match permit {
                        Ok(permit) => {
                            if let Some(next) = ready.pop_front() {
                                permit.send(next);
                            }
                        }
                        Err(_) => return,
                    }
                }
                alert = input.recv(), if input_open => match alert {
                    Some(alert) => {
                        if deadline.is_none() {
                            deadline = Some(Instant::now() + self.window);
                        }
                        batch.push(alert);
                        if batch.len() == self.max_batch {
                            queue_batch(&mut ready, &mut batch);
                        }
                    }
                    None => {
                        input_open = false;
                        queue_batch(&mut ready, &mut batch);
                    }
                }
            }
        }
    }
}

async fn wait_deadline(deadline: Option<Instant>) {
    if let Some(deadline) = deadline {
        tokio::time::sleep_until(deadline).await;
    } else {
        pending::<()>().await;
    }
}

fn queue_batch(ready: &mut VecDeque<Vec<Alert>>, batch: &mut Vec<Alert>) {
    if batch.is_empty() {
        return;
    }
    batch.sort_by(|a, b| {
        a.kind.cmp(&b.kind).then_with(|| {
            let a_id: uuid::Uuid = a.drone_id.into();
            let b_id: uuid::Uuid = b.drone_id.into();
            a_id.cmp(&b_id)
        })
    });
    ready.push_back(std::mem::take(batch));
}
