//! Deterministic, local control operations; no model routing is involved.
use crate::{
    approval::{ApprovalAuthority, ApprovalError, ProposalDecision},
    caps::ApprovalToken,
    ids::{DroneId, EscalationRequestId, InboxId, ProposalId},
    inbox::{Inbox, InboxAnswer, InboxCommand, InboxError},
    monitor::{DroneSupervisor, ProgressSnapshot},
    receipt::DroneCompletionReceipt,
    state::{
        DroneEvent, DroneFilter, DroneRecord, DroneStore, EscalationAnswer, EscalationKind,
        EscalationRecord, EscalationStatus, StateError,
    },
};
use noko_clock::Clock;
use noko_sqlitex::Database;
use noko_tasks::{TaskError, TaskStore, TopicConfig, TopicId};
use rusqlite::{OptionalExtension, params};

/// Control operation failure.
#[derive(Debug, thiserror::Error)]
pub enum ControlError {
    #[error(transparent)]
    State(#[from] StateError),
    #[error(transparent)]
    Inbox(#[from] InboxError),
    #[error(transparent)]
    Approval(#[from] ApprovalError),
    #[error(transparent)]
    Tasks(#[from] TaskError),
    #[error(transparent)]
    Sql(#[from] rusqlite::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error("drone not found")]
    NotFound,
    #[error("{0}")]
    InvalidOption(String),
    #[error("escalation is not pending")]
    NotPending,
}

/// Snapshot of one drone's durable state and latest live progress.
#[derive(Debug)]
pub struct DroneStatus {
    pub record: DroneRecord,
    pub latest_progress: Option<ProgressSnapshot>,
    pub pending_escalations: Vec<EscalationRecord>,
    pub receipt: Option<DroneCompletionReceipt>,
    pub output_ref: Option<crate::ids::OutputRefId>,
}

/// Control dependencies. These never acquire or wait for the routing queue.
pub struct DeterministicControl<'a> {
    store: DroneStore,
    inbox: &'a Inbox,
    approval: ApprovalAuthority<'a>,
    topics: &'a dyn TaskStore,
    clock: &'a dyn Clock,
    read_db: Database,
    supervisor: Option<&'a DroneSupervisor>,
}
impl<'a> DeterministicControl<'a> {
    pub fn new(
        store: DroneStore,
        inbox: &'a Inbox,
        approval: ApprovalAuthority<'a>,
        topics: &'a dyn TaskStore,
        clock: &'a dyn Clock,
        read_db: Database,
        supervisor: Option<&'a DroneSupervisor>,
    ) -> Self {
        Self {
            store,
            inbox,
            approval,
            topics,
            clock,
            read_db,
            supervisor,
        }
    }
    pub fn list_drones(&self, filter: &DroneFilter) -> Result<Vec<DroneRecord>, ControlError> {
        Ok(self.store.list(filter)?)
    }
    pub async fn drone_status(&self, id: DroneId) -> Result<DroneStatus, ControlError> {
        let record = self.store.get(id)?.ok_or(ControlError::NotFound)?;
        let mut stmt = self.read_db.connection().prepare(
            "SELECT record_json FROM escalations WHERE drone=?1 AND attempt=?2 ORDER BY request_id",
        )?;
        let rows = stmt.query_map(
            params![id.to_string(), u64::from(record.attempt).to_string()],
            |r| r.get::<_, String>(0),
        )?;
        let mut pending_escalations = Vec::new();
        for row in rows {
            let escalation: EscalationRecord = serde_json::from_str(&row?)?;
            if escalation.status == EscalationStatus::Pending {
                pending_escalations.push(escalation);
            }
        }
        let receipt_json: Option<String> = self
            .read_db
            .connection()
            .query_row(
                "SELECT receipt_json FROM receipts WHERE drone=?1 AND attempt=?2",
                params![id.to_string(), u64::from(record.attempt).to_string()],
                |r| r.get(0),
            )
            .optional()?;
        let receipt = receipt_json.map(|s| serde_json::from_str(&s)).transpose()?;
        let latest_progress = if let Some(supervisor) = self.supervisor {
            supervisor.progress(id).await
        } else {
            None
        };
        let output_ref = record.output_ref;
        Ok(DroneStatus {
            record,
            latest_progress,
            pending_escalations,
            receipt,
            output_ref,
        })
    }
    /// Validate a pending escalation and submit it for atomic supervisor resolution.
    pub fn answer(
        &self,
        drone: DroneId,
        request_id: EscalationRequestId,
        answer: EscalationAnswer,
    ) -> Result<InboxId, ControlError> {
        let record = self.store.get(drone)?.ok_or(ControlError::NotFound)?;
        let escalation = self
            .store
            .get_escalation(drone, record.attempt, &request_id)?
            .ok_or(ControlError::NotPending)?;
        if escalation.status != EscalationStatus::Pending {
            return Err(ControlError::NotPending);
        }
        if let EscalationAnswer::OptionId(id) = &answer {
            let options = match &escalation.kind {
                EscalationKind::Question { options, .. } => options.clone(),
                EscalationKind::StallExhausted | EscalationKind::HardTimeout => {
                    vec!["retry".into()]
                }
                _ => vec![],
            };
            if !options.contains(id) {
                let message = if options.is_empty() {
                    "this escalation takes no option ids; use --text".into()
                } else {
                    format!("invalid option; valid ids: {}", options.join(", "))
                };
                return Err(ControlError::InvalidOption(message));
            }
        }
        let key = format!("answer:{drone}:{}:{request_id}", u64::from(record.attempt));
        Ok(self.inbox.submit(
            &key,
            &InboxCommand::Answer {
                drone,
                request_id,
                answer: InboxAnswer::Typed(answer),
            },
        )?)
    }
    /// Record cancellation intent before notifying the host.
    pub fn cancel(&mut self, drone: DroneId) -> Result<InboxId, ControlError> {
        let record = self.store.get(drone)?.ok_or(ControlError::NotFound)?;
        self.store
            .apply_event(drone, record.attempt, &DroneEvent::CancelRequested)?;
        let key = format!("cancel:{drone}:{}", u64::from(record.attempt));
        Ok(self.inbox.submit(&key, &InboxCommand::Cancel { drone })?)
    }
    /// Resolve a proposal once; approvals submit a continuation to the host.
    pub fn approve(
        &mut self,
        proposal: ProposalId,
        decision: ProposalDecision,
    ) -> Result<Option<ApprovalToken>, ControlError> {
        let token = self.approval.decide(proposal, decision, self.clock.now())?;
        if decision == ProposalDecision::Approve {
            self.inbox.submit(
                &format!("continue-approved:{proposal}"),
                &InboxCommand::ContinueApproved { proposal },
            )?;
        }
        Ok(token)
    }
    pub fn topics(&self) -> Result<Vec<TopicConfig>, ControlError> {
        Ok(self.topics.list_topics()?)
    }
    pub fn topic(&self, id: &TopicId) -> Result<Option<TopicConfig>, ControlError> {
        Ok(self.topics.get_topic(id)?)
    }
}
