//! Host-authorized instance configuration and event registration.
use std::{collections::BTreeMap, sync::Arc};

use super::WorkflowPathPolicy;
use noko_graphql::configuration::{ConfigurationError, EventSourceInput, WorkflowInstanceInput};
use noko_workflow::instance::configuration::{Configuration, Definition, EnvironmentResolution};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

/// Resolves an opaque instance id against the host's currently approved inventory.
pub trait InstanceInventory: Send + Sync {
    fn resolve(&self, profile: &str, identity: &str) -> Option<Definition>;
}

/// A registered source and its binding, preserving all caller supplied fields.
#[derive(Clone, Serialize, Deserialize)]
pub struct EventRegistration {
    pub source: EventSource,
    pub binding: EventBinding,
}
#[derive(Clone, Serialize, Deserialize)]
pub struct EventSource {
    pub id: String,
    pub kind: String,
    pub enabled: Option<bool>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EventBinding {
    pub id: String,
    pub source_id: String,
    pub workflow_name: String,
    pub enabled: Option<bool>,
    pub input_mapping: Option<EventInputMapping>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EventInputMapping {
    pub mode: EventInputMappingMode,
    pub template: Option<Value>,
    pub mirror_to_human_input: Option<bool>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum EventInputMappingMode {
    EventInput,
    Template,
}

#[derive(Clone, Default, Serialize, Deserialize)]
pub(super) struct InstanceEventState {
    instances: BTreeMap<String, Definition>,
    events: BTreeMap<String, BTreeMap<String, EventRegistration>>,
}

/// Sensitive host-only runtime data from one authoritative generation.
pub struct InstanceEventSnapshot {
    pub revision: i32,
    pub profile: String,
    pub instance: Definition,
    pub events: Vec<EventRegistration>,
}

fn canonical(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 256
        && value.trim() == value
        && !value.chars().any(char::is_control)
}
fn field<'a>(object: &'a Map<String, Value>, key: &str) -> Result<&'a str, ConfigurationError> {
    object
        .get(key)
        .and_then(Value::as_str)
        .filter(|s| canonical(s))
        .ok_or(ConfigurationError::Invalid)
}
fn approved(
    inventory: &Arc<dyn InstanceInventory>,
    profile: &str,
    identity: &str,
) -> Result<Definition, ConfigurationError> {
    if !canonical(identity) {
        return Err(ConfigurationError::Invalid);
    }
    let def = inventory
        .resolve(profile, identity)
        .ok_or(ConfigurationError::Unavailable)?;
    if def.identity != identity
        || !canonical(&def.workflow_id)
        || !def.source_identity.as_deref().is_some_and(canonical)
    {
        return Err(ConfigurationError::Unavailable);
    }
    Ok(def)
}
fn same_binding(a: &Definition, b: &Definition) -> bool {
    a.identity == b.identity
        && a.workflow_id == b.workflow_id
        && a.source_identity == b.source_identity
}
fn valid_fields(object: &Map<String, Value>, strings: &[&str], objects: &[&str]) -> bool {
    object.get("enabled").is_none_or(Value::is_boolean)
        && strings.iter().all(|key| {
            object
                .get(*key)
                .is_none_or(|v| v.is_null() || v.is_string())
        })
        && objects.iter().all(|key| {
            object
                .get(*key)
                .is_none_or(|v| v.is_null() || v.is_object())
        })
}
impl InstanceEventState {
    fn current(
        &self,
        inventory: &Arc<dyn InstanceInventory>,
        profile: &str,
        identity: &str,
    ) -> Result<Definition, ConfigurationError> {
        let trusted = approved(inventory, profile, identity)?;
        match self.instances.get(identity) {
            Some(saved) if same_binding(saved, &trusted) => Ok(saved.clone()),
            Some(_) => Err(ConfigurationError::Unavailable),
            None => Ok(trusted),
        }
    }
    pub(super) fn snapshot(
        &self,
        inventory: &Arc<dyn InstanceInventory>,
        profile: &str,
        revision: i32,
        identity: &str,
    ) -> Result<InstanceEventSnapshot, ConfigurationError> {
        let instance = self.current(inventory, profile, identity)?;
        let events = self
            .events
            .get(identity)
            .map(|m| m.values().cloned().collect())
            .unwrap_or_default();
        Ok(InstanceEventSnapshot {
            revision,
            profile: profile.to_owned(),
            instance,
            events,
        })
    }
    pub(super) fn update(
        &mut self,
        inventory: &Arc<dyn InstanceInventory>,
        paths: &WorkflowPathPolicy,
        profile: &str,
        input: WorkflowInstanceInput,
    ) -> Result<(), ConfigurationError> {
        let mut instance = self.current(inventory, profile, &input.identity)?;
        let config: &mut Configuration = &mut instance.configuration;
        if let Some(v) = input.working_directory {
            config.working_directory = if v.trim().is_empty() {
                None
            } else {
                Some(paths.instance_path(&v, true)?)
            };
        }
        if let Some(v) = input.environment_file_path {
            config.environment_file_path = if v.trim().is_empty() {
                None
            } else {
                Some(paths.instance_path(&v, false)?)
            };
        }
        if let Some(v) = input.environment_variable_updates {
            let updates: BTreeMap<String, String> =
                serde_json::from_value(v.0).map_err(|_| ConfigurationError::Invalid)?;
            if updates.keys().any(|k| !canonical(k)) {
                return Err(ConfigurationError::Invalid);
            }
            config
                .environment_variables
                .extend(updates.into_iter().filter(|(_, value)| !value.is_empty()));
        }
        if let Some(keys) = input.environment_variables_to_clear {
            if keys.iter().any(|k| !canonical(k)) {
                return Err(ConfigurationError::Invalid);
            }
            for key in keys {
                config.environment_variables.remove(&key);
            }
        }
        if input.clear_environment_resolution.unwrap_or(false) {
            config.environment_resolution = None;
        }
        if let Some(v) = input.environment_resolution {
            let value: EnvironmentResolution =
                serde_json::from_value(v.0).map_err(|_| ConfigurationError::Invalid)?;
            config.environment_resolution = Some(value);
        }
        if let Some(v) = input.workflow_variables {
            config.default_variables =
                serde_json::from_value(v.0).map_err(|_| ConfigurationError::Invalid)?;
        }
        self.instances.insert(input.identity, instance);
        Ok(())
    }
    pub(super) fn register(
        &mut self,
        inventory: &Arc<dyn InstanceInventory>,
        profile: &str,
        input: EventSourceInput,
    ) -> Result<(), ConfigurationError> {
        let instance = self.current(inventory, profile, &input.identity)?;
        let source = input
            .source
            .0
            .as_object()
            .cloned()
            .ok_or(ConfigurationError::Invalid)?;
        let binding = input
            .binding
            .0
            .as_object()
            .cloned()
            .ok_or(ConfigurationError::Invalid)?;
        let source_id = field(&source, "id")?;
        let kind = field(&source, "kind")?;
        if !valid_fields(
            &source,
            &[
                "provider",
                "routePath",
                "secretEnv",
                "path",
                "signingSecretEnv",
                "bucket",
                "eventReceiverMode",
                "eventReceiverPath",
                "objectAccessMode",
                "rootPrefix",
            ],
            &["eventReceiver", "objectAccess", "webhook"],
        ) || !valid_fields(
            &binding,
            &[
                "eventType",
                "routineId",
                "routineStoreRoot",
                "overlapPolicy",
            ],
            &["match", "inputMapping", "execution", "mailboxBridge"],
        ) || binding.get("outputDestinations").is_some_and(|v| {
            !v.is_null() && !v.as_array().is_some_and(|a| a.iter().all(Value::is_string))
        }) || ["maxQueuedRuns", "maxConcurrentRuns"].iter().any(|k| {
            binding
                .get(*k)
                .is_some_and(|v| !v.is_null() && v.as_i64().is_none())
        }) {
            return Err(ConfigurationError::Invalid);
        }
        if !matches!(
            kind,
            "telegram-gateway"
                | "discord-gateway"
                | "slack-gateway"
                | "matrix"
                | "cron"
                | "webhooky"
                | "file-change"
        ) || field(&binding, "sourceId")? != source_id
            || field(&binding, "workflowName")? != instance.workflow_id
        {
            return Err(ConfigurationError::Invalid);
        }
        let binding_id = field(&binding, "id")?.to_owned();
        let source_id = source_id.to_owned();
        let source: EventSource = serde_json::from_value(Value::Object(source))
            .map_err(|_| ConfigurationError::Invalid)?;
        let binding: EventBinding = serde_json::from_value(Value::Object(binding))
            .map_err(|_| ConfigurationError::Invalid)?;
        if binding.input_mapping.as_ref().is_some_and(|mapping| {
            matches!(mapping.mode, EventInputMappingMode::Template) && mapping.template.is_none()
        }) {
            return Err(ConfigurationError::Invalid);
        }
        self.instances.insert(input.identity.clone(), instance);
        let registrations = self.events.entry(input.identity).or_default();
        for registration in registrations.values_mut() {
            if registration.source.id == source_id {
                registration.source.clone_from(&source);
            }
        }
        registrations.insert(binding_id, EventRegistration { source, binding });
        Ok(())
    }
}
