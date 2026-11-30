//! Host-published, read-only console state. No configuration is persisted here.
use crate::serving_admission::ServingController;
use async_graphql::async_trait::async_trait;
use noko_graphql::console::{
    ConsoleEnvironmentVariable, ConsoleInstance, ConsoleInstances, ConsoleProvider,
    ConsoleRequiredEnvironment, HostOverviewData, InstanceDefinition, OpsOverview,
};
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::{Arc, RwLock},
};

/// Host-verified metadata associated with a canonical instance identity.
#[derive(Clone, Debug)]
pub struct HostInstanceMetadata {
    pub source_kind: SourceKind,
    pub is_default: bool,
    pub enabled_at_launch: bool,
}
#[derive(Clone, Copy, Debug)]
pub enum SourceKind {
    Directory,
    Package,
}
impl SourceKind {
    fn as_str(self) -> &'static str {
        match self {
            Self::Directory => "directory",
            Self::Package => "package",
        }
    }
}
/// A live, host-observed bounded inventory; the host supplies safe identifiers and metadata.
pub type HostOverviewCallback = Arc<dyn Fn() -> Result<HostOverviewData, ()> + Send + Sync>;
/// Complete loaded configuration and its live serving handles, supplied by the host.
#[derive(Clone)]
pub struct HostConsoleSnapshot {
    pub profile: String,
    pub revision: i32,
    pub instances: Vec<InstanceDefinition>,
    pub controllers: BTreeMap<String, ServingController>,
    pub metadata: BTreeMap<String, HostInstanceMetadata>,
    pub overview: Option<HostOverviewCallback>,
}
#[derive(Debug, thiserror::Error)]
pub enum PublishError {
    #[error("invalid profile, revision, identities, or controller mapping")]
    Invalid,
    #[error("revision must increase")]
    Stale,
}
#[derive(Clone, Default)]
pub struct ConsoleHost {
    snapshot: Arc<RwLock<Option<HostConsoleSnapshot>>>,
}
impl ConsoleHost {
    /// Atomically replace the complete snapshot. Reject incomplete or stale publications.
    pub fn publish(&self, snapshot: HostConsoleSnapshot) -> Result<(), PublishError> {
        let mut ids = BTreeSet::new();
        if snapshot.profile.trim().is_empty() || snapshot.revision < 0 {
            return Err(PublishError::Invalid);
        }
        for instance in &snapshot.instances {
            let id = &instance.identity;
            if id.is_empty()
                || id.trim() != id
                || instance.workflow_id.trim().is_empty()
                || !ids.insert(id.clone())
            {
                return Err(PublishError::Invalid);
            }
        }
        if ids.len() != snapshot.metadata.len()
            || !ids.iter().all(|id| snapshot.metadata.contains_key(id))
        {
            return Err(PublishError::Invalid);
        }
        if ids.len() != snapshot.controllers.len()
            || !ids.iter().all(|id| {
                snapshot
                    .controllers
                    .get(id)
                    .is_some_and(|controller| controller.bound_to(id))
            })
        {
            return Err(PublishError::Invalid);
        }
        let handles: Vec<_> = snapshot.controllers.values().collect();
        if handles.iter().enumerate().any(|(i, handle)| {
            handles[i + 1..]
                .iter()
                .any(|other| handle.same_handle(other))
        }) {
            return Err(PublishError::Invalid);
        }
        let mut state = self.snapshot.write().unwrap_or_else(|e| e.into_inner());
        if state
            .as_ref()
            .is_some_and(|old| snapshot.revision <= old.revision)
        {
            return Err(PublishError::Stale);
        }
        *state = Some(snapshot);
        Ok(())
    }
}
fn project(snapshot: &HostConsoleSnapshot) -> Result<ConsoleInstances, ()> {
    let mut items = Vec::with_capacity(snapshot.instances.len());
    for instance in &snapshot.instances {
        let controller = snapshot.controllers.get(&instance.identity).ok_or(())?;
        let metadata = snapshot.metadata.get(&instance.identity).ok_or(())?;
        let observed = controller.observe();
        let running = i32::try_from(observed.map_or(0, |s| s.running)).map_err(|_| ())?;
        let queued = i32::try_from(observed.map_or(0, |s| s.queued)).map_err(|_| ())?;
        let (status, detail) = match observed {
            None => ("stopped", "no active generation"),
            Some(state) if state.admission_open => ("running", "admission open"),
            Some(_) => ("running", "admission closed"),
        };
        items.push(ConsoleInstance {
            id: instance.identity.clone(),
            workflow_id: instance.workflow_id.clone(),
            source_id: instance.source_identity.clone(),
            source_kind: Some(metadata.source_kind.as_str().to_owned()),
            is_default: Some(metadata.is_default),
            enabled_at_launch: Some(metadata.enabled_at_launch),
            status: status.to_owned(),
            status_detail: detail.to_owned(),
            name: instance.display_name.clone(),
            active: observed.is_some(),
            generation: observed.map(|s| s.generation.0.to_string()),
            admission_open: observed.map(|s| s.admission_open),
            running,
            queued,
            environment_variables: instance
                .configuration
                .environment_variables
                .keys()
                .map(|name| ConsoleEnvironmentVariable {
                    name: name.clone(),
                    is_set: true,
                    masked: "********".to_owned(),
                })
                .collect(),
            required_environment: instance
                .configuration
                .environment_resolution
                .as_ref()
                .map_or_else(Vec::new, |resolution| {
                    resolution
                        .required
                        .iter()
                        .map(|name| ConsoleRequiredEnvironment {
                            name: name.clone(),
                            present: instance
                                .configuration
                                .environment_variables
                                .contains_key(name)
                                .then_some(true),
                        })
                        .collect()
                }),
        });
    }
    Ok(ConsoleInstances {
        profile: snapshot.profile.clone(),
        revision: snapshot.revision,
        items,
    })
}
#[async_trait]
impl ConsoleProvider for ConsoleHost {
    async fn instances(&self) -> Result<ConsoleInstances, ()> {
        let state = self.snapshot.read().map_err(|_| ())?;
        project(state.as_ref().ok_or(())?)
    }
    async fn overview(&self) -> Result<OpsOverview, ()> {
        let snapshot = self
            .snapshot
            .read()
            .map_err(|_| ())?
            .as_ref()
            .cloned()
            .ok_or(())?;
        let callback = snapshot.overview.as_ref().ok_or(())?;
        let data = callback()?;
        let instances = project(&snapshot)?;
        Ok(OpsOverview {
            profile: instances.profile,
            revision: instances.revision,
            instances: instances.items,
            workflows: data.workflows.clone(),
            workflows_truncated: data.workflows_truncated,
            runs: data.runs.clone(),
            runs_truncated: data.runs_truncated,
        })
    }
}
