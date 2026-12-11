//! Escalation cards with an at-most-once local submission fence.
use ratatui::{
    Frame,
    layout::Rect,
    widgets::{Block, Borders, Paragraph, Wrap},
};
use std::sync::{
    Arc, Mutex, TryLockError,
    mpsc::{SyncSender, TrySendError},
};

/// Escalation kinds displayed by the operator queue.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CardKind {
    Question,
    Permission,
    LaunchApproval,
    DiscoveryApproval,
    Blocked,
    StalledBacklog,
}

/// An attempt-scoped escalation from the host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Card {
    pub id: u64,
    pub attempt_id: u64,
    pub kind: CardKind,
    pub summary: String,
    /// Host-provided absolute deadline, evaluated on every frame.
    pub deadline: Option<std::time::SystemTime>,
    /// D29 conflict zones assigned to a discovery proposal.
    pub conflict_zones: Vec<String>,
    /// Host-assigned approval class for a discovery proposal.
    pub approval_class: Option<String>,
    pub resolved: bool,
}

/// Resolution sent to the authoritative host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Resolution {
    pub card_id: u64,
    pub attempt_id: u64,
    pub decision: String,
}

/// Reasons a resolution was not queued.
#[derive(Debug, PartialEq, Eq)]
pub enum ResolveError {
    MissingOrResolved,
    Unavailable,
    Busy,
    /// The host command queue has reached its capacity.
    Full,
}

/// Shared fence ensures clones cannot submit the same card twice.
#[derive(Debug, Clone, Default)]
pub struct NeedsYouQueue {
    cards: Arc<Mutex<Vec<Card>>>,
}

impl NeedsYouQueue {
    /// Create a queue from authoritative host cards.
    #[must_use]
    pub fn new(cards: Vec<Card>) -> Self {
        Self {
            cards: Arc::new(Mutex::new(cards)),
        }
    }

    /// Queue one attempt-matching decision atomically. A full or closed channel
    /// leaves the card pending, allowing a retry. The host must also enforce the
    /// fence across clients and validate the decision.
    pub fn resolve(
        &self,
        card_id: u64,
        attempt_id: u64,
        decision: String,
        sender: &SyncSender<Resolution>,
    ) -> Result<(), ResolveError> {
        let mut cards = match self.cards.try_lock() {
            Ok(cards) => cards,
            Err(TryLockError::Poisoned(error)) => error.into_inner(),
            Err(TryLockError::WouldBlock) => return Err(ResolveError::Busy),
        };
        let card = cards
            .iter_mut()
            .find(|c| c.id == card_id && c.attempt_id == attempt_id && !c.resolved)
            .ok_or(ResolveError::MissingOrResolved)?;
        match super::submit(
            sender,
            Resolution {
                card_id,
                attempt_id,
                decision,
            },
        ) {
            Ok(()) => {
                card.resolved = true;
                Ok(())
            }
            Err(TrySendError::Full(_)) => Err(ResolveError::Full),
            Err(TrySendError::Disconnected(_)) => Err(ResolveError::Unavailable),
        }
    }

    /// Copy the current display state without exposing its lock.
    #[must_use]
    pub fn cards(&self) -> Option<Vec<Card>> {
        match self.cards.try_lock() {
            Ok(cards) => Some(cards.clone()),
            Err(TryLockError::Poisoned(error)) => Some(error.into_inner().clone()),
            Err(TryLockError::WouldBlock) => None,
        }
    }
}

/// Render pending and resolved cards and their host-supplied countdowns.
pub fn render(frame: &mut Frame<'_>, area: Rect, queue: &NeedsYouQueue) {
    let cards = queue.cards();
    let lines = cards
        .as_deref()
        .unwrap_or_default()
        .iter()
        .map(|card| {
            format!(
                "#{}/{} {:?}: {} | {}{}",
                card.id,
                card.attempt_id,
                card.kind,
                card.summary,
                if card.resolved { "resolved" } else { "pending" },
                card.deadline
                    .map(|deadline| {
                        let seconds = remaining_seconds(deadline, std::time::SystemTime::now());
                        format!(" | {seconds}s remaining")
                    })
                    .unwrap_or_default()
            ) + &if card.kind == CardKind::DiscoveryApproval {
                format!(
                    " | zones: {} | approval: {}",
                    card.conflict_zones.join(", "),
                    card.approval_class.as_deref().unwrap_or("unassigned")
                )
            } else {
                String::new()
            }
        })
        .collect::<Vec<_>>()
        .join("\n");
    let lines = if cards.is_some() {
        lines
    } else {
        "Queue temporarily unavailable".into()
    };
    frame.render_widget(
        Paragraph::new(lines)
            .wrap(Wrap { trim: false })
            .block(Block::default().borders(Borders::ALL).title("Needs You")),
        area,
    );
}

fn remaining_seconds(deadline: std::time::SystemTime, now: std::time::SystemTime) -> u64 {
    deadline.duration_since(now).unwrap_or_default().as_secs()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn poisoned_queue_recovers_for_display_and_submission() {
        let queue = NeedsYouQueue::new(vec![Card {
            id: 1,
            attempt_id: 2,
            kind: CardKind::Question,
            summary: "question".into(),
            deadline: None,
            conflict_zones: vec![],
            approval_class: None,
            resolved: false,
        }]);
        let poisoned = queue.clone();
        let _ = std::thread::spawn(move || {
            let _guard = poisoned.cards.lock().unwrap();
            panic!("poison synthetic queue");
        })
        .join();
        assert_eq!(queue.cards().unwrap().len(), 1);
        let (sender, receiver) = std::sync::mpsc::sync_channel(1);
        assert_eq!(queue.resolve(1, 2, "yes".into(), &sender), Ok(()));
        assert_eq!(receiver.try_recv().unwrap().attempt_id, 2);
    }

    #[test]
    fn countdown_ticks_and_saturates_at_zero() {
        use std::time::{Duration, UNIX_EPOCH};
        let deadline = UNIX_EPOCH + Duration::from_secs(10);
        assert_eq!(remaining_seconds(deadline, UNIX_EPOCH), 10);
        assert_eq!(
            remaining_seconds(deadline, UNIX_EPOCH + Duration::from_secs(4)),
            6
        );
        assert_eq!(
            remaining_seconds(deadline, UNIX_EPOCH + Duration::from_secs(11)),
            0
        );
    }
}
