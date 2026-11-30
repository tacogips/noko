//! Durable configuration authority for settings owned by this domain.
use std::collections::BTreeMap;
use std::sync::Arc;

use async_graphql::async_trait::async_trait;
use noko_graphql::configuration::{
    AppearanceConfiguration, AssistantConfiguration, ConfigurationError, ConfigurationOperation,
    ConfigurationProvider, ConfigurationResult, ConfigurationRevision, ConfigurationView,
    HttpConfiguration, ModelCatalog,
};
use serde::{Deserialize, Serialize};

use super::{
    ConfigurationStore, InstanceEventSnapshot, InstanceInventory, TransactionError,
    WorkflowPathPolicy, WorkflowPathsSnapshot, instance_events::InstanceEventState,
    workflow_paths::WorkflowPathState,
};

/// Host-supplied defaults and runtime information used to initialize and project settings.
#[derive(Clone)]
pub struct ConfigurationDefaults {
    pub profile: String,
    pub assistance: String,
    pub vendor: String,
    pub model: String,
    pub model_catalogs: Vec<ModelCatalog>,
    pub color_scheme: String,
    pub color_options: Vec<String>,
    pub http_enabled: bool,
    pub http_port: u16,
    pub bound_port: Option<u16>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Profile {
    pub assistance: String,
    pub vendor: String,
    pub model: String,
    pub color_scheme: String,
    #[serde(default)]
    workflow_paths: WorkflowPathState,
    #[serde(default)]
    instance_events: InstanceEventState,
}
#[derive(Serialize, Deserialize)]
pub struct State {
    pub revision: i32,
    pub active_profile: String,
    pub profiles: BTreeMap<String, Profile>,
    pub http_enabled: bool,
    pub http_port: u16,
}

/// A provider whose persisted state is the authority for its exposed settings.
pub struct DurableConfigurationProvider {
    store: ConfigurationStore,
    defaults: ConfigurationDefaults,
    workflow_paths: Option<WorkflowPathPolicy>,
    inventory: Option<Arc<dyn InstanceInventory>>,
}
impl DurableConfigurationProvider {
    /// Constructs an authority with trusted host defaults and an existing private store.
    pub fn new(
        store: ConfigurationStore,
        defaults: ConfigurationDefaults,
    ) -> Result<Self, ConfigurationError> {
        if !valid_name(&defaults.profile)
            || !valid_text(&defaults.assistance)
            || !defaults.color_options.contains(&defaults.color_scheme)
            || !valid_model(&defaults, &defaults.vendor, &defaults.model)
            || defaults.http_port == 0
        {
            return Err(ConfigurationError::Invalid);
        }
        Ok(Self {
            store,
            defaults,
            workflow_paths: None,
            inventory: None,
        })
    }

    /// Attach the host's approved instance inventory.
    #[must_use]
    pub fn with_instance_inventory(mut self, inventory: Arc<dyn InstanceInventory>) -> Self {
        self.inventory = Some(inventory);
        self
    }

    /// Read private runtime configuration after rechecking the current inventory binding.
    pub fn instance_snapshot(
        &self,
        identity: &str,
    ) -> Result<InstanceEventSnapshot, ConfigurationError> {
        let inventory = self
            .inventory
            .as_ref()
            .ok_or(ConfigurationError::Unavailable)?;
        let state = self.snapshot()?;
        state
            .profiles
            .get(&state.active_profile)
            .ok_or(ConfigurationError::IoFailure)?
            .instance_events
            .snapshot(inventory, &state.active_profile, state.revision, identity)
    }
    /// Construct a provider with explicit filesystem grants for workflow paths.
    pub fn with_workflow_paths(
        store: ConfigurationStore,
        defaults: ConfigurationDefaults,
        policy: WorkflowPathPolicy,
    ) -> Result<Self, ConfigurationError> {
        let mut provider = Self::new(store, defaults)?;
        provider.workflow_paths = Some(policy);
        Ok(provider)
    }

    /// Return the active profile's approved workflow roots and configuration generation.
    pub fn workflow_paths_snapshot(&self) -> Result<WorkflowPathsSnapshot, ConfigurationError> {
        let policy = self
            .workflow_paths
            .as_ref()
            .ok_or(ConfigurationError::Unavailable)?;
        let state = self.snapshot()?;
        let profile = state
            .profiles
            .get(&state.active_profile)
            .ok_or(ConfigurationError::IoFailure)?;
        policy.snapshot(
            &profile.workflow_paths,
            &state.active_profile,
            state.revision,
        )
    }

    fn initial(&self) -> State {
        let p = Profile {
            assistance: self.defaults.assistance.clone(),
            vendor: self.defaults.vendor.clone(),
            model: self.defaults.model.clone(),
            color_scheme: self.defaults.color_scheme.clone(),
            workflow_paths: WorkflowPathState::default(),
            instance_events: InstanceEventState::default(),
        };
        State {
            revision: 0,
            active_profile: self.defaults.profile.clone(),
            profiles: BTreeMap::from([(self.defaults.profile.clone(), p)]),
            http_enabled: self.defaults.http_enabled,
            http_port: self.defaults.http_port,
        }
    }
    /// Load the authoritative persisted generation, or trusted initial defaults.
    pub fn snapshot(&self) -> Result<State, ConfigurationError> {
        let state: State = self
            .store
            .snapshot()
            .map_err(|_| ConfigurationError::IoFailure)
            .map(|state| state.unwrap_or_else(|| self.initial()))?;
        self.validate_state(&state)?;
        Ok(state)
    }

    fn validate_state(&self, state: &State) -> Result<(), ConfigurationError> {
        if state.revision < 0
            || state.http_port == 0
            || state.profiles.len() > 256
            || !state.profiles.contains_key(&state.active_profile)
            || state.profiles.iter().any(|(name, profile)| {
                !valid_name(name)
                    || !valid_text(&profile.assistance)
                    || !valid_model(&self.defaults, &profile.vendor, &profile.model)
                    || !self.defaults.color_options.contains(&profile.color_scheme)
            })
        {
            return Err(ConfigurationError::IoFailure);
        }
        Ok(())
    }
    fn project(&self, state: &State) -> Result<ConfigurationView, ConfigurationError> {
        let profile = state
            .profiles
            .get(&state.active_profile)
            .ok_or(ConfigurationError::IoFailure)?;
        let paths = self
            .workflow_paths
            .as_ref()
            .map(|policy| {
                policy.snapshot(
                    &profile.workflow_paths,
                    &state.active_profile,
                    state.revision,
                )
            })
            .transpose()?;
        let workflow_storage = paths.as_ref().map(WorkflowPathsSnapshot::project);
        let workflow_directories = paths
            .into_iter()
            .flat_map(|paths| paths.additional_directories)
            .map(|path| path.to_string_lossy().into_owned())
            .collect();
        Ok(ConfigurationView {
            profile: state.active_profile.clone(),
            revision: state.revision,
            assistant: AssistantConfiguration {
                assistance: profile.assistance.clone(),
                vendor: profile.vendor.clone(),
                model: profile.model.clone(),
                model_catalogs: self.defaults.model_catalogs.clone(),
            },
            appearance: AppearanceConfiguration {
                color_scheme: profile.color_scheme.clone(),
                options: self.defaults.color_options.clone(),
            },
            server: HttpConfiguration {
                is_enabled: state.http_enabled,
                configured_port: i32::from(state.http_port),
                bound_port: self.defaults.bound_port.map(i32::from),
                restart_required: self.defaults.bound_port
                    != state.http_enabled.then_some(state.http_port),
                state: if self.defaults.bound_port.is_some() {
                    "running"
                } else {
                    "stopped"
                }
                .into(),
            },
            profiles: state.profiles.keys().cloned().collect(),
            workflow_directories,
            workflow_storage,
        })
    }
}
fn valid_text(value: &str) -> bool {
    !value.is_empty() && value.len() <= 256 && !value.chars().any(char::is_control)
}
fn valid_name(value: &str) -> bool {
    valid_text(value)
        && value != "."
        && value != ".."
        && value
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_'))
}
fn valid_model(defaults: &ConfigurationDefaults, vendor: &str, model: &str) -> bool {
    defaults
        .model_catalogs
        .iter()
        .any(|c| c.vendor == vendor && c.models.iter().any(|m| m == model))
}
fn fence(state: &State, revision: i32, profile: Option<&str>) -> Result<(), ConfigurationError> {
    if revision != state.revision || profile.is_some_and(|p| p != state.active_profile) {
        return Err(ConfigurationError::Conflict);
    }
    Ok(())
}
#[async_trait]
impl ConfigurationProvider for DurableConfigurationProvider {
    async fn configuration(&self) -> Result<ConfigurationView, ConfigurationError> {
        let state = self.snapshot()?;
        self.project(&state)
    }
    async fn mutate(
        &self,
        operation: ConfigurationOperation,
    ) -> Result<ConfigurationResult, ConfigurationError> {
        if (self.inventory.is_none()
            && matches!(
                operation,
                ConfigurationOperation::UpdateWorkflowInstance(_)
                    | ConfigurationOperation::RegisterEventSource(_)
            ))
            || (self.workflow_paths.is_none()
                && matches!(operation, ConfigurationOperation::UpdateWorkflowInstance(_)))
            || (self.workflow_paths.is_none()
                && matches!(
                    operation,
                    ConfigurationOperation::AddWorkflowDirectory(_)
                        | ConfigurationOperation::UpdateWorkflowStorage(_)
                ))
        {
            return Err(ConfigurationError::Unavailable);
        }
        self.store
            .change_with_directories(|state: Option<State>| {
                let mut state = state.unwrap_or_else(|| self.initial());
                self.validate_state(&state)?;
                let next_revision = state
                    .revision
                    .checked_add(1)
                    .ok_or(ConfigurationError::Invalid)?;
                let mut directories = None;
                let mut revision_only = false;
                match operation {
                    ConfigurationOperation::Assistant(input) => {
                        fence(
                            &state,
                            input.expected_revision,
                            Some(&input.expected_profile),
                        )?;
                        let profile = state
                            .profiles
                            .get_mut(&state.active_profile)
                            .ok_or(ConfigurationError::IoFailure)?;
                        if let Some(value) = input.assistance {
                            if !valid_text(&value) {
                                return Err(ConfigurationError::Invalid);
                            }
                            profile.assistance = value;
                        }
                        if let Some(value) = input.vendor {
                            profile.vendor = value;
                        }
                        if let Some(value) = input.model {
                            profile.model = value;
                        }
                        if !valid_model(&self.defaults, &profile.vendor, &profile.model) {
                            return Err(ConfigurationError::Invalid);
                        }
                    }
                    ConfigurationOperation::Appearance(input) => {
                        fence(
                            &state,
                            input.expected_revision,
                            Some(&input.expected_profile),
                        )?;
                        if !self.defaults.color_options.contains(&input.color_scheme) {
                            return Err(ConfigurationError::Invalid);
                        }
                        state
                            .profiles
                            .get_mut(&state.active_profile)
                            .ok_or(ConfigurationError::IoFailure)?
                            .color_scheme = input.color_scheme;
                    }
                    ConfigurationOperation::Http(input) => {
                        fence(&state, input.expected_revision, None)?;
                        if let Some(port) = input.configured_port {
                            state.http_port = u16::try_from(port)
                                .ok()
                                .filter(|p| *p != 0)
                                .ok_or(ConfigurationError::Invalid)?;
                        }
                        if let Some(enabled) = input.is_enabled {
                            state.http_enabled = enabled;
                        }
                    }
                    ConfigurationOperation::CreateProfile(input) => {
                        fence(
                            &state,
                            input.expected_revision,
                            Some(&input.expected_profile),
                        )?;
                        if !valid_name(&input.name)
                            || state.profiles.contains_key(&input.name)
                            || state.profiles.len() >= 256
                        {
                            return Err(ConfigurationError::Invalid);
                        }
                        let mut template = state
                            .profiles
                            .get(&state.active_profile)
                            .ok_or(ConfigurationError::IoFailure)?
                            .clone();
                        template.workflow_paths = WorkflowPathState::default();
                        template.instance_events = InstanceEventState::default();
                        state.profiles.insert(input.name, template);
                    }
                    ConfigurationOperation::RemoveProfile(input) => {
                        fence(
                            &state,
                            input.expected_revision,
                            Some(&input.expected_profile),
                        )?;
                        if input.name == state.active_profile
                            || state.profiles.remove(&input.name).is_none()
                        {
                            return Err(ConfigurationError::Invalid);
                        }
                    }
                    ConfigurationOperation::SwitchProfile(input) => {
                        fence(
                            &state,
                            input.expected_revision,
                            Some(&input.expected_profile),
                        )?;
                        if !state.profiles.contains_key(&input.name) {
                            return Err(ConfigurationError::Invalid);
                        }
                        state.active_profile = input.name;
                    }
                    ConfigurationOperation::AddWorkflowDirectory(input) => {
                        fence(
                            &state,
                            input.expected_revision,
                            Some(&input.expected_profile),
                        )?;
                        let policy = self
                            .workflow_paths
                            .as_ref()
                            .ok_or(ConfigurationError::Unavailable)?;
                        let profile = state
                            .profiles
                            .get_mut(&state.active_profile)
                            .ok_or(ConfigurationError::IoFailure)?;
                        policy.add(&mut profile.workflow_paths, &input.path)?;
                        revision_only = true;
                    }
                    ConfigurationOperation::UpdateWorkflowStorage(input) => {
                        fence(
                            &state,
                            input.expected_revision,
                            Some(&input.expected_profile),
                        )?;
                        let policy = self
                            .workflow_paths
                            .as_ref()
                            .ok_or(ConfigurationError::Unavailable)?;
                        let profile = state
                            .profiles
                            .get_mut(&state.active_profile)
                            .ok_or(ConfigurationError::IoFailure)?;
                        directories = Some(policy.set_storage(
                            &mut profile.workflow_paths,
                            &state.active_profile,
                            input.directory.as_deref(),
                        )?);
                    }
                    ConfigurationOperation::UpdateWorkflowInstance(input) => {
                        fence(
                            &state,
                            input.expected_revision,
                            Some(&input.expected_profile),
                        )?;
                        let profile = state
                            .profiles
                            .get_mut(&state.active_profile)
                            .ok_or(ConfigurationError::IoFailure)?;
                        profile.instance_events.update(
                            self.inventory
                                .as_ref()
                                .ok_or(ConfigurationError::Unavailable)?,
                            self.workflow_paths
                                .as_ref()
                                .ok_or(ConfigurationError::Unavailable)?,
                            &state.active_profile,
                            input,
                        )?;
                        revision_only = true;
                    }
                    ConfigurationOperation::RegisterEventSource(input) => {
                        fence(
                            &state,
                            input.expected_revision,
                            Some(&input.expected_profile),
                        )?;
                        let profile = state
                            .profiles
                            .get_mut(&state.active_profile)
                            .ok_or(ConfigurationError::IoFailure)?;
                        profile.instance_events.register(
                            self.inventory
                                .as_ref()
                                .ok_or(ConfigurationError::Unavailable)?,
                            &state.active_profile,
                            input,
                        )?;
                        revision_only = true;
                    }
                }
                state.revision = next_revision;
                let view = self.project(&state)?;
                let result = if revision_only {
                    ConfigurationResult::Revision(ConfigurationRevision {
                        profile: state.active_profile.clone(),
                        revision: state.revision,
                    })
                } else {
                    ConfigurationResult::View(Box::new(view))
                };
                Ok((state, result, directories))
            })
            .map_err(|error| match error {
                TransactionError::Storage => ConfigurationError::IoFailure,
                TransactionError::Rejected(error) => error,
            })
    }
}
