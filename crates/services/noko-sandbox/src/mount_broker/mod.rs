//! Fail-closed building blocks for the Linux directory broker.
//!
//! These are not an engine adapter: namespace, source provenance, effective
//! guest DAC and lifecycle fencing still need qualification before staging.
mod custody;
mod engine_authority;
mod engine_io;
mod executor;
mod helper;
mod output;
mod owned_config;
mod podman_authority;
mod podman_oci;
mod provision;
mod transport;

pub use custody::{
    Custody, EngineIntent, EngineProfile, Grant, Lease, LostCreateOutcome, OwnedStageFailure,
    RetirementFailure, StageBinding, StageFailure, Workload,
};
pub use engine_authority::{EngineGeneration, EngineSession, FullContainerId, HostEngineConfig};
pub use engine_io::EngineIoControl;
pub use executor::{AttemptSetupFailure, ContainerObservation, DockerEngine, ScopedAttempt};
pub use helper::{
    ChannelSetupFailure, HelperChannel, HelperCommand, HelperLaunch, HelperReply, HelperSession,
    decode_helper_command,
};
pub use output::OutputPoll;
pub use podman_authority::{PodmanEngineIdentity, PodmanStorageAuthority};
pub use provision::{
    HostNativeGrant, HostStageProvision, HostStageWitness, OwnedStageBinding, ProvisionFailure,
};
pub use transport::{DirectorySlot, ReceivedRequest, Rights, receive};
