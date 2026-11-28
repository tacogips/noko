//! Version selection for ACP server negotiation.

mod router;
pub mod turn;

pub use router::{AgentConn, AgentFuture, Server, V1Agent, V2Agent};

/// The negotiation phase of a server connection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NegotiationPhase {
    Uninitialized,
    Initialized(u16),
    Locked(u16),
}

/// Select the greatest hosted protocol version that does not exceed the request.
#[must_use]
pub fn select_version(hosted: &[u16], requested: u16) -> Option<u16> {
    hosted
        .iter()
        .copied()
        .filter(|version| *version <= requested)
        .max()
}

/// Result of applying an input to the negotiation gate.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NegotiationResult {
    Ignored,
    Accepted(u16),
    Dispatched(u16),
    Error(i64),
}

impl NegotiationPhase {
    /// Select a hosted version before the connection becomes locked.
    pub fn initialize(&mut self, hosted: &[u16], requested: u64) -> NegotiationResult {
        if matches!(self, Self::Locked(_)) {
            return NegotiationResult::Error(-32600);
        }
        let Ok(requested) = u16::try_from(requested) else {
            return NegotiationResult::Error(-32602);
        };
        match select_version(hosted, requested) {
            Some(version) => {
                *self = Self::Initialized(version);
                NegotiationResult::Accepted(version)
            }
            None => NegotiationResult::Error(-32022),
        }
    }

    /// Lock the version on the first non-initialize request.
    pub fn request(&mut self) -> NegotiationResult {
        match *self {
            Self::Uninitialized => NegotiationResult::Error(-32600),
            Self::Initialized(version) | Self::Locked(version) => {
                *self = Self::Locked(version);
                NegotiationResult::Dispatched(version)
            }
        }
    }

    /// Notifications do not alter negotiation state.
    #[must_use]
    pub const fn notification(&self) -> NegotiationResult {
        NegotiationResult::Ignored
    }
}

#[cfg(test)]
mod tests {
    use super::{NegotiationPhase, NegotiationResult, select_version};

    #[test]
    fn selects_greatest_compatible_version() {
        assert_eq!(select_version(&[1, 4, 2], 3), Some(2));
        assert_eq!(select_version(&[3, 4], 2), None);
        assert_eq!(select_version(&[], 2), None);
    }

    #[test]
    fn negotiation_locks_on_first_request() {
        let mut phase = NegotiationPhase::Uninitialized;
        assert_eq!(phase.notification(), NegotiationResult::Ignored);
        assert_eq!(phase.request(), NegotiationResult::Error(-32600));
        assert_eq!(phase.initialize(&[1, 2], 3), NegotiationResult::Accepted(2));
        assert_eq!(phase.initialize(&[1, 2], 1), NegotiationResult::Accepted(1));
        assert_eq!(phase.request(), NegotiationResult::Dispatched(1));
        assert_eq!(
            phase.initialize(&[1, 2], 2),
            NegotiationResult::Error(-32600)
        );
    }

    #[test]
    fn failed_negotiation_preserves_phase() {
        let mut phase = NegotiationPhase::Uninitialized;
        assert_eq!(phase.initialize(&[2], 1), NegotiationResult::Error(-32022));
        assert_eq!(
            phase.initialize(&[2], 65536),
            NegotiationResult::Error(-32602)
        );
        assert_eq!(phase, NegotiationPhase::Uninitialized);
    }
}
