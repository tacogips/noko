//! Admission of the bundle files of a container command (D-P11-BUNDLE-CMD).

use std::sync::Arc;

use noko_sandbox::{ContainerRuntime, GuestSettings, ResolvedContainer};
use noko_workflow::{
    guest_bundle::{GUEST_BUNDLE_ROOT, GuestBundle, bundle_relative},
    model::{NodeId, execution::CommandExecution},
};
use serde_json::Value;

use super::{NativeNodeError, command_error};

/// The verified bundle of one command node and its guest working directory.
pub(super) struct Bundled {
    bundle: Option<Arc<GuestBundle>>,
    working_dir: Option<String>,
}

fn in_bundle(path: &str) -> bool {
    path == GUEST_BUNDLE_ROOT || bundle_relative(path).is_some()
}

pub(super) fn admit(
    node: &NodeId,
    payload: &Value,
    target: &ResolvedContainer,
    execution: &CommandExecution,
) -> Result<Bundled, NativeNodeError> {
    let refused = |message: &str| command_error(node, message);
    let bundle = GuestBundle::from_payload(payload).map_err(|error| refused(&error.to_string()))?;
    let Some(bundle) = bundle else {
        return Ok(Bundled {
            bundle: None,
            working_dir: None,
        });
    };
    if target.runtime() == ContainerRuntime::AppleContainer {
        return Err(refused(
            "bundle files are delivered only through Docker or Podman; Apple Container is not \
             supported for them",
        ));
    }
    if let Some(path) = bundle_relative(&execution.executable) {
        let file = bundle
            .file(path)
            .ok_or_else(|| refused("the executable is not an admitted bundle file"))?;
        if !file.executable {
            return Err(refused(&format!(
                "script {path} is not executable; run chmod u+x on it"
            )));
        }
    }
    Ok(Bundled {
        working_dir: execution
            .working_directory
            .clone()
            .filter(|path| in_bundle(path)),
        bundle: Some(Arc::new(bundle)),
    })
}

impl Bundled {
    /// The authored directory that still has to name a host directory.
    pub(super) fn host_directory(&self, authored: Option<String>) -> Option<String> {
        authored.filter(|_| self.working_dir.is_none())
    }

    pub(super) fn apply(self, target: ResolvedContainer) -> ResolvedContainer {
        let Some(bundle) = self.bundle else {
            return target;
        };
        let guest = GuestSettings {
            working_dir: self.working_dir,
            bundle: Some(bundle),
            ..target.guest().clone()
        };
        target.with_guest(guest)
    }
}
