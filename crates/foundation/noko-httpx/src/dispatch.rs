//! Positive-evidence dispatch classification matching the formal model.
use crate::{Attempt, ErrInfo, Event, Outcome, Stage, WriteRetryDecision};
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DispatchFailure {
    pub stage: Stage,
    pub last_stage: Stage,
    pub bytes_written: bool,
    pub reused_conn: bool,
    pub status: Option<u16>,
}
impl DispatchFailure {
    pub fn not_dispatched(&self) -> bool {
        self.status.is_none() && !self.bytes_written && self.stage <= Stage::Tls
    }
    pub fn outcome(&self) -> Outcome {
        if self.status.is_some() {
            Outcome::Rejected
        } else if self.not_dispatched() {
            Outcome::NotDispatched
        } else {
            Outcome::Unknown
        }
    }
    pub fn write_retry_decision(&self, safe_method: bool) -> WriteRetryDecision {
        if self.bytes_written {
            WriteRetryDecision::Unknown
        } else if self.status.is_some() || !safe_method {
            WriteRetryDecision::Stop
        } else {
            WriteRetryDecision::Retry
        }
    }
}
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct DispatchTracker {
    pub cur: Attempt,
    pub best_stage: Stage,
    pub pre_canceled: bool,
    pub observer_attached: bool,
    pub ever_handed_over: bool,
    pub pre_handoff_failure_observed: bool,
    pub https: bool,
}
impl DispatchTracker {
    pub fn step(&mut self, event: Event) {
        let stage = event.stage();
        if event == Event::AttemptStart {
            self.cur = Attempt::default();
            self.pre_handoff_failure_observed = false;
        } else {
            self.cur.stage = self.cur.stage.max(stage);
        }
        if let Event::ConnHandedOver(reused) = event {
            self.ever_handed_over = true;
            self.cur.reused = reused;
        }
        if matches!(
            event,
            Event::DnsDone(false) | Event::ConnectDone(false) | Event::TlsFailed
        ) {
            self.pre_handoff_failure_observed = true;
        }
        self.best_stage = self.best_stage.max(stage);
    }
    pub fn run(&mut self, events: impl IntoIterator<Item = Event>) {
        for event in events {
            self.step(event);
        }
    }
    pub fn classify(&self, status: Option<u16>, err: Option<ErrInfo>) -> DispatchFailure {
        let fallback = match err {
            Some(e) if e.is_dns => Stage::Dns,
            Some(e) if e.is_context => Stage::None,
            Some(_) if self.https => Stage::Tls,
            Some(_) => Stage::Connect,
            None => Stage::None,
        };
        let stage = if status.is_some() {
            Stage::Response
        } else if self.pre_canceled && !self.ever_handed_over {
            Stage::None
        } else {
            self.best_stage.max(fallback)
        };
        let proven = !self.ever_handed_over
            && (self.pre_canceled
                || (self.observer_attached
                    && self.pre_handoff_failure_observed
                    && stage <= Stage::Tls));
        DispatchFailure {
            stage,
            last_stage: self.cur.stage.min(stage),
            bytes_written: !proven,
            reused_conn: self.cur.reused,
            status,
        }
    }
    pub fn not_dispatched(&self, status: Option<u16>, err: Option<ErrInfo>) -> bool {
        self.classify(status, err).not_dispatched()
    }
    pub fn outcome(&self, status: Option<u16>, err: Option<ErrInfo>) -> Outcome {
        self.classify(status, err).outcome()
    }
    pub fn write_retry_decision(
        &self,
        status: Option<u16>,
        err: Option<ErrInfo>,
        safe_method: bool,
    ) -> WriteRetryDecision {
        self.classify(status, err).write_retry_decision(safe_method)
    }
}
