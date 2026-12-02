use crate::composition::execution::frames::Frame;
use noko_session::{ExecutionStatus, SessionSnapshot};
use std::collections::HashMap;

pub(super) struct Monitor {
    warning_ms: u64,
    interval_ms: u64,
    last_poll: Option<std::time::Instant>,
    epochs: HashMap<String, chrono::DateTime<chrono::Utc>>,
}
impl Monitor {
    pub(super) fn new(warning_ms: Option<u64>, interval_ms: Option<u64>) -> Self {
        Self {
            warning_ms: warning_ms.unwrap_or(120_000),
            interval_ms: interval_ms.unwrap_or(1_000),
            last_poll: None,
            epochs: HashMap::new(),
        }
    }
    pub(super) fn poll(&mut self, snapshot: &SessionSnapshot, mode: &str) {
        let instant = std::time::Instant::now();
        if self.last_poll.is_some_and(|last| {
            instant.duration_since(last).as_millis() < u128::from(self.interval_ms)
        }) {
            return;
        }
        self.last_poll = Some(instant);
        let now = chrono::Utc::now();
        for execution in snapshot
            .executions
            .iter()
            .filter(|e| e.status == ExecutionStatus::Running)
        {
            let mut isolated = snapshot.clone();
            isolated.executions = vec![execution.clone()];
            let event_age =
                noko_observe::summarize_snapshot(&isolated, now).latest_backend_event_age_ms;
            let start_age =
                u64::try_from((now - execution.started_at).num_milliseconds()).unwrap_or(0);
            let age = event_age.map_or(start_age, |event| event.min(start_age));
            let epoch =
                now - chrono::Duration::milliseconds(i64::try_from(age).unwrap_or(i64::MAX));
            let id = execution.execution_id.to_string();
            if age < self.warning_ms {
                self.epochs.remove(&id);
                continue;
            }
            if self
                .epochs
                .get(&id)
                .is_some_and(|previous| epoch <= *previous + chrono::Duration::milliseconds(2))
            {
                continue;
            }
            self.epochs.insert(id.clone(), epoch);
            let frame = Frame::AgentSilenceWarning {
                session_id: snapshot.session_id.to_string(),
                step_id: execution.step_id.to_string(),
                execution_id: id,
                silent_ms: age,
            };
            if mode == "jsonl" {
                println!("{}", serde_json::to_string(&frame).unwrap_or_default());
            } else {
                eprintln!(
                    "agent silence warning: session {} step {} execution {} silent for {} ms",
                    snapshot.session_id, execution.step_id, execution.execution_id, age
                );
            }
        }
    }
}
