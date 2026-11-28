#![forbid(unsafe_code)]

pub mod client;
pub mod execute;
pub mod manager;

/// Manager link execution state. A failed step permanently halts this run.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct LinkProgress {
    pub invite_done: bool,
    pub lookup_done: bool,
    pub accept_done: bool,
    pub halted: bool,
}

/// Steps must be completed in this order.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LinkStep {
    Invite,
    Lookup,
    Accept,
}

impl LinkProgress {
    /// Return the next step without repeating any completed step.
    #[must_use]
    pub fn next_step(self) -> Option<LinkStep> {
        if self.halted || self.accept_done {
            None
        } else if !self.invite_done {
            Some(LinkStep::Invite)
        } else if !self.lookup_done {
            Some(LinkStep::Lookup)
        } else {
            Some(LinkStep::Accept)
        }
    }

    /// Record the result of the expected step; reject out-of-order updates.
    pub fn record(&mut self, step: LinkStep, success: bool) -> bool {
        if self.next_step() != Some(step) {
            return false;
        }
        if !success {
            self.halted = true;
            return true;
        }
        match step {
            LinkStep::Invite => self.invite_done = true,
            LinkStep::Lookup => self.lookup_done = true,
            LinkStep::Accept => self.accept_done = true,
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn failed_lookup_never_repeats_invite() {
        let mut p = LinkProgress::default();
        assert!(p.record(LinkStep::Invite, true));
        assert!(p.record(LinkStep::Lookup, false));
        assert_eq!(p.next_step(), None);
        assert!(!p.record(LinkStep::Invite, true));
    }
    #[test]
    fn failed_accept_halts() {
        let mut p = LinkProgress::default();
        assert!(p.record(LinkStep::Invite, true));
        assert!(p.record(LinkStep::Lookup, true));
        assert!(p.record(LinkStep::Accept, false));
        assert_eq!(p.next_step(), None);
    }
}
