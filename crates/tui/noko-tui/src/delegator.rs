//! Session-preserving, redacted handoffs between ACP harnesses.

use std::collections::HashMap;

use noko_redact::Redactor;

use crate::views::drone_inspector::RedactedText;

/// ACP harnesses supported by the delegator.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum HarnessId {
    ClaudeCode,
    Codex,
    Gemini,
    Cursor,
    OpenCode,
    Kiro,
    Muse,
}

/// A native session and the last canonical turn it has received.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HarnessSessionBinding {
    pub harness_id: HarnessId,
    pub acp_session_id: u64,
    pub synced_through_turn: u64,
    pub session_alive: bool,
}

/// Capabilities bounded by the host and topic ceiling on each handoff.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct SandboxCaps {
    pub workspace_write: bool,
    pub network: bool,
    pub mutating_plugins: bool,
}

impl SandboxCaps {
    #[must_use]
    pub fn intersect(self, other: Self) -> Self {
        Self {
            workspace_write: self.workspace_write && other.workspace_write,
            network: self.network && other.network,
            mutating_plugins: self.mutating_plugins && other.mutating_plugins,
        }
    }
}

/// A handoff selected and successfully dispatched to a harness.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HarnessHandoffPlan {
    ReuseAlreadySynced {
        acp_session_id: u64,
    },
    ResumeNativeDelta {
        acp_session_id: u64,
        from_turn_exclusive: u64,
        to_turn_inclusive: u64,
    },
    FreshSessionWithSummary {
        new_session_id: u64,
        redacted_summary: RedactedText,
    },
}

/// Only sanitized text is accepted by a harness transport.
#[allow(async_fn_in_trait)]
pub trait HarnessTransport {
    type Error;
    async fn reuse(
        &mut self,
        harness: HarnessId,
        session: u64,
        caps: SandboxCaps,
    ) -> Result<(), Self::Error>;
    async fn resume(
        &mut self,
        harness: HarnessId,
        session: u64,
        delta: &[(u64, RedactedText)],
        caps: SandboxCaps,
    ) -> Result<(), Self::Error>;
    async fn fresh(
        &mut self,
        harness: HarnessId,
        session: u64,
        summary: &RedactedText,
        caps: SandboxCaps,
    ) -> Result<(), Self::Error>;
}

/// A rejected transition or an ACP transport failure.
#[derive(Debug, PartialEq, Eq)]
pub enum HandoffError<E> {
    TurnInFlight,
    NoTurnInFlight,
    InvalidBinding,
    CounterExhausted,
    RedactionFailed,
    Transport(E),
}

/// Text admitted by the trusted host-side thread producer.
///
/// External callers cannot construct this type from arbitrary drone output:
///
/// ```compile_fail
/// use noko_tui::delegator::{CanonicalText, CanonicalTurn};
/// let _ = CanonicalTurn::Text(CanonicalText("raw drone output"));
/// ```
pub struct CanonicalText<'a>(&'a str);

impl<'a> CanonicalText<'a> {
    /// Admit text at the host-owned thread boundary.
    pub(crate) fn from_host(text: &'a str) -> Self {
        Self(text)
    }
}

/// Canonical thread input; drone output is represented only by an opaque identifier.
pub enum CanonicalTurn<'a> {
    Text(CanonicalText<'a>),
    DroneOutputRef(noko_orchestrator::ids::OutputRefId),
}

/// A single logical thread. Mutable access serializes turn and handoff transitions.
pub struct Delegator {
    active: HarnessId,
    in_flight: bool,
    current_turn: u64,
    next_session_id: u64,
    bindings: HashMap<HarnessId, HarnessSessionBinding>,
    ceiling: SandboxCaps,
    effective: SandboxCaps,
    turns: Vec<RedactedText>,
}

impl Delegator {
    /// Construct the handoff state from a canonical host-owned thread.
    pub fn from_host_thread(
        thread: &noko_app_core::canonical_thread::CanonicalThread,
        active: HarnessId,
        next_session_id: u64,
        host: SandboxCaps,
        topic: SandboxCaps,
        redactor: &Redactor,
    ) -> Result<Self, HandoffError<()>> {
        use noko_app_core::canonical_thread::CanonicalTurn as HostTurn;
        let mut delegator = Self::new(active, next_session_id, host, topic);
        for record in thread.turns() {
            let turn = match record {
                HostTurn::Text(text) => {
                    CanonicalTurn::Text(CanonicalText::from_host(text.as_str()))
                }
                HostTurn::DroneOutputRef(id) => CanonicalTurn::DroneOutputRef(*id),
            };
            delegator.begin_turn()?;
            delegator.finish_turn(turn, redactor)?;
        }
        Ok(delegator)
    }

    /// Refresh the host-owned transcript without treating imported turns as delivered.
    /// Existing turns must remain unchanged so a rewritten thread cannot reuse a binding.
    pub fn sync_host_thread(
        &mut self,
        thread: &noko_app_core::canonical_thread::CanonicalThread,
        redactor: &Redactor,
    ) -> Result<(), HandoffError<()>> {
        let fresh = Self::from_host_thread(
            thread,
            self.active,
            self.next_session_id,
            self.ceiling,
            self.ceiling,
            redactor,
        )?;
        if fresh.turns.len() < self.turns.len()
            || fresh
                .turns
                .iter()
                .zip(&self.turns)
                .any(|(a, b)| a.as_str() != b.as_str())
        {
            return Err(HandoffError::InvalidBinding);
        }
        self.turns = fresh.turns;
        self.current_turn = fresh.current_turn;
        Ok(())
    }

    #[must_use]
    pub fn new(
        active: HarnessId,
        next_session_id: u64,
        host: SandboxCaps,
        topic: SandboxCaps,
    ) -> Self {
        let ceiling = host.intersect(topic);
        Self {
            active,
            in_flight: false,
            current_turn: 0,
            next_session_id,
            bindings: HashMap::new(),
            ceiling,
            effective: ceiling,
            turns: Vec::new(),
        }
    }

    #[must_use]
    pub fn active(&self) -> HarnessId {
        self.active
    }
    #[must_use]
    pub fn current_turn(&self) -> u64 {
        self.current_turn
    }
    #[must_use]
    pub fn effective_caps(&self) -> SandboxCaps {
        self.effective
    }
    #[must_use]
    pub fn binding(&self, harness: HarnessId) -> Option<&HarnessSessionBinding> {
        self.bindings.get(&harness)
    }

    /// Marks a native session expired; it will never be reused.
    pub fn expire(&mut self, harness: HarnessId) {
        if let Some(binding) = self.bindings.get_mut(&harness) {
            binding.session_alive = false;
        }
    }

    pub fn begin_turn(&mut self) -> Result<(), HandoffError<()>> {
        if self.in_flight {
            return Err(HandoffError::TurnInFlight);
        }
        self.in_flight = true;
        Ok(())
    }

    /// Release a cancelled or crashed turn without recording it.
    pub fn abort_turn(&mut self) -> Result<(), HandoffError<()>> {
        if !self.in_flight {
            return Err(HandoffError::NoTurnInFlight);
        }
        self.in_flight = false;
        Ok(())
    }

    /// Record a settled canonical turn, preserving drone output only as a reference.
    pub fn finish_turn(
        &mut self,
        turn: CanonicalTurn<'_>,
        redactor: &Redactor,
    ) -> Result<(), HandoffError<()>> {
        if !self.in_flight {
            return Err(HandoffError::NoTurnInFlight);
        }
        let next = self
            .current_turn
            .checked_add(1)
            .ok_or(HandoffError::CounterExhausted)?;
        let text = match turn {
            CanonicalTurn::Text(text) => text.0.to_owned(),
            CanonicalTurn::DroneOutputRef(id) => format!("[drone output reference {id}]"),
        };
        let clean = redactor
            .scrub_response(&text)
            .map_err(|_| HandoffError::RedactionFailed)?;
        self.turns.push(RedactedText::scrub(redactor, &clean));
        self.current_turn = next;
        if let Some(binding) = self.bindings.get_mut(&self.active) {
            binding.synced_through_turn = next;
        }
        self.in_flight = false;
        Ok(())
    }

    /// Dispatch first and commit state only on success. Summary is scrubbed before
    /// bounding, so truncation cannot expose part of a configured secret.
    pub async fn switch<T: HarnessTransport>(
        &mut self,
        target: HarnessId,
        requested: SandboxCaps,
        redactor: &Redactor,
        transport: &mut T,
    ) -> Result<HarnessHandoffPlan, HandoffError<T::Error>> {
        if self.in_flight {
            return Err(HandoffError::TurnInFlight);
        }
        let caps = self.ceiling.intersect(requested);
        let existing = self.bindings.get(&target).cloned();
        let plan = match existing.as_ref().filter(|b| b.session_alive) {
            Some(binding) if binding.synced_through_turn == self.current_turn => {
                transport
                    .reuse(target, binding.acp_session_id, caps)
                    .await
                    .map_err(HandoffError::Transport)?;
                HarnessHandoffPlan::ReuseAlreadySynced {
                    acp_session_id: binding.acp_session_id,
                }
            }
            Some(binding) if binding.synced_through_turn < self.current_turn => {
                let delta = self
                    .turns
                    .iter()
                    .enumerate()
                    .skip(binding.synced_through_turn as usize)
                    .map(|(i, text)| {
                        let clean = redactor
                            .scrub_response(text.as_str())
                            .map_err(|_| HandoffError::RedactionFailed)?;
                        Ok(((i as u64) + 1, RedactedText::scrub(redactor, &clean)))
                    })
                    .collect::<Result<Vec<_>, HandoffError<T::Error>>>()?;
                transport
                    .resume(target, binding.acp_session_id, &delta, caps)
                    .await
                    .map_err(HandoffError::Transport)?;
                HarnessHandoffPlan::ResumeNativeDelta {
                    acp_session_id: binding.acp_session_id,
                    from_turn_exclusive: binding.synced_through_turn,
                    to_turn_inclusive: self.current_turn,
                }
            }
            Some(_) => return Err(HandoffError::InvalidBinding),
            None => {
                let old_next = existing
                    .as_ref()
                    .map_or(Some(0), |b| b.acp_session_id.checked_add(1))
                    .ok_or(HandoffError::CounterExhausted)?;
                let id = self.next_session_id.max(old_next);
                let next = id.checked_add(1).ok_or(HandoffError::CounterExhausted)?;
                let summary = self
                    .turns
                    .iter()
                    .map(RedactedText::as_str)
                    .collect::<Vec<_>>()
                    .join("\n");
                let clean = redactor
                    .scrub_response(&summary)
                    .map_err(|_| HandoffError::RedactionFailed)?;
                const LIMIT: usize = 4096;
                const MARKER: &str = "[earlier context omitted]\n";
                let length = clean.chars().count();
                let bounded: String = if length > LIMIT {
                    let tail = LIMIT - MARKER.chars().count();
                    format!(
                        "{MARKER}{}",
                        clean.chars().skip(length - tail).collect::<String>()
                    )
                } else {
                    clean
                };
                let clean = redactor
                    .scrub_response(&bounded)
                    .map_err(|_| HandoffError::RedactionFailed)?;
                let redacted_summary = RedactedText::scrub(redactor, &clean);
                transport
                    .fresh(target, id, &redacted_summary, caps)
                    .await
                    .map_err(HandoffError::Transport)?;
                self.next_session_id = next;
                HarnessHandoffPlan::FreshSessionWithSummary {
                    new_session_id: id,
                    redacted_summary,
                }
            }
        };
        let id = match &plan {
            HarnessHandoffPlan::ReuseAlreadySynced { acp_session_id }
            | HarnessHandoffPlan::ResumeNativeDelta { acp_session_id, .. } => *acp_session_id,
            HarnessHandoffPlan::FreshSessionWithSummary { new_session_id, .. } => *new_session_id,
        };
        self.bindings.insert(
            target,
            HarnessSessionBinding {
                harness_id: target,
                acp_session_id: id,
                synced_through_turn: self.current_turn,
                session_alive: true,
            },
        );
        self.active = target;
        self.effective = caps;
        Ok(plan)
    }
}

pub mod acp;

#[cfg(test)]
mod tests;
