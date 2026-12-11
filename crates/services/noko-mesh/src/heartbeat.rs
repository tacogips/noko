//! Sequence-bound heartbeat liveness tracking.

use std::time::Duration;

/// The peer's current liveness classification.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PeerHealth {
    Online { missed: u64 },
    Suspected { missed: u64 },
    Offline,
}

/// Validated missed-heartbeat thresholds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Thresholds {
    suspect: u64,
    offline: u64,
}

impl Thresholds {
    /// Constructs thresholds when zero is strictly below suspect and suspect below offline.
    pub fn new(suspect: u64, offline: u64) -> Result<Self, InvalidThresholds> {
        if suspect == 0 || suspect >= offline {
            return Err(InvalidThresholds);
        }
        Ok(Self { suspect, offline })
    }
}

impl Default for Thresholds {
    fn default() -> Self {
        Self {
            suspect: 2,
            offline: 4,
        }
    }
}

/// Invalid liveness thresholds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InvalidThresholds;

impl std::fmt::Display for InvalidThresholds {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("heartbeat thresholds must satisfy 0 < suspect < offline")
    }
}

impl std::error::Error for InvalidThresholds {}

/// Default interval between heartbeat ticks.
pub const DEFAULT_TICK: Duration = Duration::from_secs(5);

/// Peer health and the outstanding probe sequence.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HeartbeatState {
    pub health: PeerHealth,
    pub pending_seq: Option<u64>,
    pub next_seq: u64,
}

impl Default for HeartbeatState {
    fn default() -> Self {
        Self {
            health: PeerHealth::Online { missed: 0 },
            pending_seq: None,
            next_seq: 0,
        }
    }
}

impl HeartbeatState {
    /// Starts a new probe, replacing any earlier outstanding sequence.
    pub fn next_probe(&mut self) -> u64 {
        let seq = self.next_seq;
        self.next_seq = self.next_seq.wrapping_add(1);
        self.pending_seq = Some(seq);
        seq
    }

    /// Applies a sequence-bound acknowledgement using the Lean transition.
    pub fn on_ack(&mut self, session_ready: bool, ack_seq: u64) {
        if self.health == PeerHealth::Offline {
            self.pending_seq = None;
        } else if session_ready && self.pending_seq == Some(ack_seq) {
            self.health = PeerHealth::Online { missed: 0 };
            self.pending_seq = None;
        }
    }

    /// Advances one missed tick without regressing a suspected peer.
    pub fn on_miss(&mut self, thresholds: Thresholds) {
        self.health = match self.health {
            PeerHealth::Offline => PeerHealth::Offline,
            PeerHealth::Online { missed } => {
                let next = missed.saturating_add(1);
                if next >= thresholds.offline {
                    PeerHealth::Offline
                } else if next >= thresholds.suspect {
                    PeerHealth::Suspected { missed: next }
                } else {
                    PeerHealth::Online { missed: next }
                }
            }
            PeerHealth::Suspected { missed } => {
                let next = missed.saturating_add(1);
                if next >= thresholds.offline {
                    PeerHealth::Offline
                } else {
                    PeerHealth::Suspected { missed: next }
                }
            }
        };
    }

    /// Resets liveness after an authenticated hello, retaining the sequence counter.
    pub fn reset_after_hello(&mut self) {
        self.health = PeerHealth::Online { missed: 0 };
        self.pending_seq = None;
    }
}
