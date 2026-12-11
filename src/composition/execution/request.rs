//! Combined local launch controls and host-owned overrides.
use super::{host_overrides::HostOverrides, provider::LocalRunOverrides};
use noko_graphql::execution::{ExecuteWorkflowInput, LaunchControls};

pub(crate) struct LocalLaunch {
    pub input: ExecuteWorkflowInput,
    pub controls: LaunchControls,
    pub run: LocalRunOverrides,
    pub host: HostOverrides,
}
