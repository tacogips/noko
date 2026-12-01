//! Shared, explicitly scoped primitives for Git finalization.
mod backend;
mod commit;
mod config_admission;
mod grant_candidate;
mod host_identity;
mod plumbing;
mod prepare;
mod process;
mod ref_cas;
mod repository;
mod state_root;
mod store;
mod transport;
mod transport_journal;
mod transport_process;
mod transport_snapshot;
mod transport_transaction;

pub use backend::{GitCommitBackend, HostGitCommitBackend};
pub use commit::{
    CommitBackend, CommitBinding, CommitError, CommitInput, CommitJournal, CommitResult,
    FinalizationPhase, IndexState, Observed, finalize_commit, finalize_commit_with_bootstrap,
    finalize_commit_with_custody,
};
pub use config_admission::{ConfigBinding, RepositoryLayout, admit_local_config};
pub use grant_candidate::{CommitGrantCandidate, GrantCandidateError};
pub use host_identity::HostCommitIdentity;
pub use plumbing::GitPlumbing;
pub use prepare::{PreparePolicy, prepare_commit, prepare_commit_with_identity};
pub use process::{GitInvocation, TrustedGitExecutable};
pub use ref_cas::{attempt_ref_cas, observe_reflog};
pub use repository::{RepositoryIdentity, RepositoryPaths};
pub use state_root::{BootstrapCustody, BootstrapFinalization, BootstrapStore, GitStateRoot};
pub use store::{EmptyHooks, FinalizationStore, StoreError};

pub use transport::{
    ApprovedDestination, Isolation, TransportDisposition, TransportError, TransportPort,
    TransportResult, TransportSnapshot, publish, push,
};

pub use transport_journal::{
    JournalStoreError, ReplayDisposition, TransportBinding, TransportJournal,
    TransportJournalStore, TransportReceipt,
};

pub use transport_transaction::{
    DurableTransportError, DurableTransportResult, TransportPolicy, finalize_transport,
    finalize_transport_with_bootstrap,
};

pub use transport_process::{ProcessTransport, TransportProcess, transport_capability_digest};

pub use transport_snapshot::{CommitEvidence, inspect_transport_snapshot};
