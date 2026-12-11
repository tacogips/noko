//! Cross-crate ports for launching and supervising drones.
use crate::{
    caps::ResolvedLaunchPlan,
    ids::{AttemptId, DroneId, EscalationRequestId},
    receipt::DroneTerminalStatus,
    state::{DroneEvent, EscalationAnswer, EscalationKind},
};
use noko_tasks::{TopicConfig, TopicId};
use std::{future::Future, path::PathBuf, pin::Pin, time::Duration};
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;
#[derive(Debug, Clone)]
pub enum DroneSignal {
    Event(DroneEvent),
    Progress {
        seq: u64,
        step: Option<String>,
        elapsed_ms: u64,
    },
    Escalation {
        request_id: EscalationRequestId,
        kind: EscalationKind,
    },
}
#[derive(Clone)]
pub struct DroneEventSink {
    sender: mpsc::Sender<DroneSignal>,
}
impl DroneEventSink {
    pub fn channel() -> (Self, mpsc::Receiver<DroneSignal>) {
        let (sender, receiver) = mpsc::channel(1024);
        (Self { sender }, receiver)
    }
    pub async fn send(
        &self,
        signal: DroneSignal,
    ) -> Result<(), mpsc::error::SendError<DroneSignal>> {
        self.sender.send(signal).await
    }
}
#[derive(Debug, Clone)]
pub struct OutputPayload {
    pub media_type: String,
    pub path: PathBuf,
}
#[derive(Debug, Clone)]
pub struct LaunchOutcome {
    pub terminal: DroneTerminalStatus,
    pub exit_code: Option<i32>,
    pub steps_completed: u32,
    pub artifacts: Vec<PathBuf>,
    pub output: OutputPayload,
}
#[derive(Debug, Clone, thiserror::Error)]
#[error("launch failed: {0}")]
pub struct LaunchError(pub String);
#[derive(Debug, Clone, thiserror::Error)]
#[error("remote execution failed: {0}")]
pub struct RemoteError(pub String);
/// Delivery status for a specific remote attempt.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DelegateOutcome {
    Accepted,
    Rejected,
    Uncertain,
}
#[derive(Debug, Clone)]
pub struct RemoteAck {
    pub accepted: bool,
}

pub trait DroneLauncher: Send + Sync {
    fn launch<'a>(
        &'a self,
        plan: &'a ResolvedLaunchPlan,
        sink: DroneEventSink,
        cancellation: CancellationToken,
    ) -> BoxFuture<'a, Result<LaunchOutcome, LaunchError>>;
    /// Delivery is at least once; repeated `(drone, attempt, request_id)` keys must be ignored.
    fn answer<'a>(
        &'a self,
        drone: DroneId,
        attempt: AttemptId,
        request_id: EscalationRequestId,
        answer: EscalationAnswer,
    ) -> BoxFuture<'a, Result<(), LaunchError>>;
}
pub trait RemoteDroneExecutor: Send + Sync {
    fn delegate<'a>(
        &'a self,
        plan: &'a ResolvedLaunchPlan,
        env: &'a str,
    ) -> BoxFuture<'a, Result<RemoteAck, RemoteError>>;
    /// Ambiguous transport errors must be reconciled rather than retried.
    fn delegate_outcome<'a>(
        &'a self,
        plan: &'a ResolvedLaunchPlan,
        env: &'a str,
    ) -> BoxFuture<'a, DelegateOutcome> {
        Box::pin(async move {
            match self.delegate(plan, env).await {
                Ok(ack) if ack.accepted => DelegateOutcome::Accepted,
                Ok(_) => DelegateOutcome::Rejected,
                Err(_) => DelegateOutcome::Uncertain,
            }
        })
    }
    /// Query the node using the original drone and attempt identifiers. An
    /// unsupported or unavailable query must remain uncertain.
    fn query_attempt(
        &self,
        _drone: DroneId,
        _attempt: AttemptId,
    ) -> BoxFuture<'_, DelegateOutcome> {
        Box::pin(async { DelegateOutcome::Uncertain })
    }
    fn cancel_remote(
        &self,
        drone: DroneId,
        attempt: AttemptId,
    ) -> BoxFuture<'_, Result<(), RemoteError>>;
    /// Delivery is at least once; repeated `(drone, attempt, request_id)` keys must be ignored.
    fn deliver_answer(
        &self,
        drone: DroneId,
        attempt: AttemptId,
        request_id: EscalationRequestId,
        answer: EscalationAnswer,
    ) -> BoxFuture<'_, Result<(), RemoteError>>;
}
#[derive(Debug, Clone)]
pub struct PlacementRequest {
    /// Stable identity used to reserve capacity for this placement.
    pub drone_id: crate::ids::DroneId,
    pub topic: TopicConfig,
    pub required_tags: Vec<String>,
    pub required_capabilities: Vec<String>,
    pub required_vendors: Vec<String>,
    /// Vendors available to the local executor.
    pub local_vendors: Vec<String>,
    /// Capabilities available to the local executor.
    pub local_capabilities: Vec<String>,
    pub lightweight: bool,
    pub pin: Option<String>,
    pub force_local: bool,
    pub exclude: Vec<String>,
}
impl PlacementRequest {
    /// Whether local execution meets the request without delegation.
    pub fn local_eligible(&self) -> bool {
        self.required_tags.is_empty()
            && self.topic.delegatable_tags.is_empty()
            && self
                .required_vendors
                .iter()
                .all(|vendor| self.local_vendors.contains(vendor))
            && self
                .required_capabilities
                .iter()
                .all(|capability| self.local_capabilities.contains(capability))
    }
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PlacementDecision {
    Local,
    Remote(String),
    NoEligibleNode(String),
}
pub trait PlacementPort: Send + Sync {
    fn place(&self, request: &PlacementRequest) -> PlacementDecision;
}
pub struct LocalOnlyPlacement;
impl PlacementPort for LocalOnlyPlacement {
    fn place(&self, request: &PlacementRequest) -> PlacementDecision {
        if (request.pin.is_some() && !request.force_local) || !request.local_eligible() {
            PlacementDecision::NoEligibleNode("remote placement is unavailable".into())
        } else {
            PlacementDecision::Local
        }
    }
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TurnKind {
    Route,
    GenerateWorkflow,
    ResearchAnswer,
    Distill,
}
#[derive(Debug, Clone)]
pub struct StructuredTurn {
    pub kind: TurnKind,
    pub topic: TopicId,
    pub input: serde_json::Value,
    pub timeout: Duration,
}
#[derive(Debug, Clone, thiserror::Error)]
#[error("turn failed: {0}")]
pub struct TurnError(pub String);
pub trait TurnRunner: Send + Sync {
    fn run_structured(
        &self,
        turn: StructuredTurn,
    ) -> BoxFuture<'_, Result<serde_json::Value, TurnError>>;
}
#[derive(Debug, Clone)]
pub struct CatalogEntry {
    pub workflow_id: String,
    pub content_sha256: String,
    pub tags: Vec<String>,
    pub description: String,
}
pub trait WorkflowCatalogPort: Send + Sync {
    fn list(&self) -> Vec<CatalogEntry>;
    fn load(&self, id: &str) -> Option<(serde_json::Value, String)>;
}

/// Test doubles only; these must never be wired by composition.
pub mod testing {
    use super::*;
    use std::{collections::VecDeque, sync::Mutex};
    #[derive(Default)]
    pub struct ScriptedTurnRunner {
        pub results: Mutex<VecDeque<Result<serde_json::Value, TurnError>>>,
        pub inputs: Mutex<Vec<StructuredTurn>>,
    }
    impl TurnRunner for ScriptedTurnRunner {
        fn run_structured(
            &self,
            turn: StructuredTurn,
        ) -> BoxFuture<'_, Result<serde_json::Value, TurnError>> {
            Box::pin(async move {
                self.inputs
                    .lock()
                    .map_err(|_| TurnError("input lock poisoned".into()))?
                    .push(turn);
                self.results
                    .lock()
                    .map_err(|_| TurnError("results lock poisoned".into()))?
                    .pop_front()
                    .unwrap_or_else(|| Err(TurnError("no scripted turn".into())))
            })
        }
    }
    pub type ScriptedLaunch = (Vec<DroneSignal>, Result<LaunchOutcome, LaunchError>);
    pub type RecordedAnswer = (DroneId, AttemptId, EscalationRequestId, EscalationAnswer);
    #[derive(Default)]
    pub struct ScriptedLauncher {
        pub scripts: Mutex<VecDeque<ScriptedLaunch>>,
        pub answers: Mutex<Vec<RecordedAnswer>>,
        pub cancels: Mutex<Vec<(DroneId, AttemptId)>>,
        pub plans: Mutex<Vec<ResolvedLaunchPlan>>,
    }
    impl DroneLauncher for ScriptedLauncher {
        fn launch<'a>(
            &'a self,
            plan: &'a ResolvedLaunchPlan,
            sink: DroneEventSink,
            cancellation: CancellationToken,
        ) -> BoxFuture<'a, Result<LaunchOutcome, LaunchError>> {
            Box::pin(async move {
                self.plans
                    .lock()
                    .map_err(|_| LaunchError("plan lock poisoned".into()))?
                    .push(plan.clone());
                let (signals, result) = self
                    .scripts
                    .lock()
                    .map_err(|_| LaunchError("script lock poisoned".into()))?
                    .pop_front()
                    .ok_or_else(|| LaunchError("no scripted launch".into()))?;
                for signal in signals {
                    tokio::select! {
                        () = cancellation.cancelled() => {
                            self.cancels.lock().map_err(|_| LaunchError("cancel lock poisoned".into()))?.push((plan.drone_id, plan.attempt));
                            return Err(LaunchError("launch cancelled".into()));
                        }
                        sent = sink.send(signal) => { sent.map_err(|_| LaunchError("signal receiver closed".into()))?; }
                    }
                }
                if cancellation.is_cancelled() {
                    self.cancels
                        .lock()
                        .map_err(|_| LaunchError("cancel lock poisoned".into()))?
                        .push((plan.drone_id, plan.attempt));
                    return Err(LaunchError("launch cancelled".into()));
                }
                result
            })
        }
        fn answer<'a>(
            &'a self,
            drone: DroneId,
            attempt: AttemptId,
            request_id: EscalationRequestId,
            answer: EscalationAnswer,
        ) -> BoxFuture<'a, Result<(), LaunchError>> {
            Box::pin(async move {
                let mut answers = self
                    .answers
                    .lock()
                    .map_err(|_| LaunchError("answer lock poisoned".into()))?;
                if !answers
                    .iter()
                    .any(|(d, a, r, _)| (*d, *a, r) == (drone, attempt, &request_id))
                {
                    answers.push((drone, attempt, request_id, answer));
                }
                Ok(())
            })
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn scripted_launcher_ignores_redelivered_answer() {
        let launcher = testing::ScriptedLauncher::default();
        let drone = uuid::Uuid::now_v7().try_into().unwrap();
        let attempt = 1_u64.try_into().unwrap();
        let request: EscalationRequestId = "request-1".parse().unwrap();
        let answer = EscalationAnswer::OptionId("yes".into());
        launcher
            .answer(drone, attempt, request.clone(), answer.clone())
            .await
            .unwrap();
        launcher
            .answer(drone, attempt, request, answer)
            .await
            .unwrap();
        assert_eq!(launcher.answers.lock().unwrap().len(), 1);
    }
}
