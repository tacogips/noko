//! Algebraic lifecycle states.
use serde::{Deserialize, Serialize};

macro_rules! states {
    ($name:ident { $($variant:ident),+ $(,)? }) => {
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
        #[serde(rename_all = "camelCase")]
        pub enum $name { $($variant),+ }
    };
}
states!(WorkOrigin {
    Cli,
    Chat,
    Tracker,
    Schedule,
    Api
});
states!(IntentState {
    Open,
    Fulfilled,
    Abandoned
});
states!(TaskState {
    Draft,
    Ready,
    Scheduled,
    Waiting,
    Running,
    Verifying,
    NeedsDecision,
    Succeeded,
    Failed,
    Cancelled,
    Superseded
});
states!(AttemptState {
    Prepared,
    Running,
    Terminal,
    Reconciled
});
states!(LaunchPhase {
    Reserved,
    Authorized,
    NodeStarted,
    Fenced,
    Terminal
});
states!(ViolationAction {
    Fail,
    Warn,
    AskDirector
});
states!(RepositoryIsolation { Shared, Worktree });
impl TaskState {
    /// True once no further task decisions may be applied.
    #[must_use]
    pub fn is_terminal(self) -> bool {
        matches!(
            self,
            Self::Succeeded | Self::Failed | Self::Cancelled | Self::Superseded
        )
    }
}
