//! Map workflow container declarations to host-authorized selections.

#![forbid(unsafe_code)]

use std::path::PathBuf;

use noko_workflow::{
    instance::sandbox::{ContainerSelection as WorkflowSelection, Runtime, Sandbox},
    model::execution::ContainerExecution,
};

use crate::{
    ContainerError, ContainerInventory, ContainerRegistry, ContainerRuntime, ContainerSelection,
    ContainerTarget, DefaultContainerOverrides, ResolvedContainer,
};

/// A workflow container decision that must be handled by container dispatch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WorkflowContainer<'a> {
    /// A D22 selection admitted by the host container registry and inventory.
    Resolved(ResolvedContainer),
    /// An explicitly declared legacy automatic runtime with its original inputs.
    ///
    /// Only the legacy container runtime policy may resolve this variant.
    LegacyAuto {
        image: Option<&'a str>,
        runner_path: Option<&'a str>,
    },
    /// An execution declaration using the original image/build and runnerKind fields.
    ///
    /// Pass this to the legacy container runtime policy without reinterpreting it
    /// as the registered default.
    LegacyExecution(&'a ContainerExecution),
}

/// Failure to admit or resolve a workflow container selection.
#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum WorkflowContainerError {
    #[error("invalid workflow container declaration: {0}")]
    InvalidDeclaration(&'static str),
    #[error(transparent)]
    Selection(#[from] ContainerError),
}

impl ContainerRegistry {
    /// Validate a workflow sandbox and resolve its optional container backend.
    ///
    /// Only a non-container backend returns `None`. A selectorless container
    /// backend uses the registered default and returns an error if unavailable.
    pub fn resolve_workflow_sandbox<'a>(
        &self,
        sandbox: &'a Sandbox,
        overrides: &DefaultContainerOverrides,
        inventory: &ContainerInventory,
    ) -> Result<Option<WorkflowContainer<'a>>, WorkflowContainerError> {
        sandbox
            .validate()
            .map_err(WorkflowContainerError::InvalidDeclaration)?;
        sandbox
            .container_selection()
            .map(|selection| self.resolve_workflow_selection(selection, overrides, inventory))
            .transpose()
    }

    /// Resolve a typed container node. Every successful decision requires a
    /// container backend, including legacy execution and automatic runtime.
    pub fn resolve_workflow_execution<'a>(
        &self,
        execution: &'a ContainerExecution,
        overrides: &DefaultContainerOverrides,
        inventory: &ContainerInventory,
    ) -> Result<WorkflowContainer<'a>, WorkflowContainerError> {
        let Some(selection) = execution.container_selection() else {
            return Ok(WorkflowContainer::LegacyExecution(execution));
        };
        // The public declaration can also be constructed without the workflow decoder.
        if execution.runner_kind.is_some() {
            return Err(WorkflowContainerError::InvalidDeclaration(
                "container selection conflicts with legacy runner kind",
            ));
        }
        if matches!(selection, WorkflowSelection::Default)
            && (execution.profile.is_some()
                || execution.image.is_some()
                || execution.runner_path.is_some())
        {
            return Err(WorkflowContainerError::InvalidDeclaration(
                "default container cannot specify an override",
            ));
        }
        if execution.profile.is_some()
            && execution
                .runtime
                .as_ref()
                .is_some_and(|runtime| *runtime != Runtime::Auto)
        {
            return Err(WorkflowContainerError::InvalidDeclaration(
                "container profile conflicts with runtime",
            ));
        }
        self.resolve_workflow_selection(selection, overrides, inventory)
    }

    /// The runtime a workflow selection names, before any inventory lookup.
    #[must_use]
    pub fn workflow_runtime(
        &self,
        selection: WorkflowSelection<'_>,
        overrides: &DefaultContainerOverrides,
    ) -> Option<ContainerRuntime> {
        let selection = host_selection(selection).ok()??;
        self.selected_runtime(&selection, overrides)
    }

    fn resolve_workflow_selection<'a>(
        &self,
        selection: WorkflowSelection<'a>,
        overrides: &DefaultContainerOverrides,
        inventory: &ContainerInventory,
    ) -> Result<WorkflowContainer<'a>, WorkflowContainerError> {
        let Some(selection) = host_selection(selection)? else {
            let WorkflowSelection::Runtime {
                image, runner_path, ..
            } = selection
            else {
                return Err(WorkflowContainerError::InvalidDeclaration(
                    "unsupported container selection",
                ));
            };
            return Ok(WorkflowContainer::LegacyAuto { image, runner_path });
        };
        Ok(WorkflowContainer::Resolved(
            self.resolve(&selection, overrides, inventory)?,
        ))
    }
}

/// The host form of a workflow selection; `None` for the legacy automatic runtime.
fn host_selection(
    selection: WorkflowSelection<'_>,
) -> Result<Option<ContainerSelection>, WorkflowContainerError> {
    Ok(Some(match selection {
        WorkflowSelection::Default => ContainerSelection::Default,
        WorkflowSelection::Profile {
            name,
            image,
            runner_path,
        } => ContainerSelection::Concrete(ContainerTarget::Profile {
            name: name.to_owned(),
            image: image.map(str::to_owned),
            runner_path: runner_path.map(PathBuf::from),
        }),
        WorkflowSelection::Runtime {
            runtime,
            image,
            runner_path,
        } => {
            let runtime = match runtime {
                Runtime::Auto => return Ok(None),
                Runtime::Default => {
                    return Err(WorkflowContainerError::InvalidDeclaration(
                        "registered default must use the default selector",
                    ));
                }
                Runtime::AppleContainer => ContainerRuntime::AppleContainer,
                Runtime::Docker => ContainerRuntime::Docker,
                Runtime::Podman => ContainerRuntime::Podman,
            };
            ContainerSelection::Concrete(ContainerTarget::Runtime {
                runtime,
                image: image.map(str::to_owned),
                runner_path: runner_path.map(PathBuf::from),
            })
        }
    }))
}
