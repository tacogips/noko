use std::collections::BTreeSet;

use crate::{
    manifest::{PluginId, PluginManifest},
    resolution::{ResolvedAction, ResolvedCommand},
};

use super::InvocationError;

/// Set of exact host scope names.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct ScopeSet(BTreeSet<String>);

impl ScopeSet {
    /// Create a scope set from trusted host configuration.
    pub fn new(
        scopes: impl IntoIterator<Item = impl Into<String>>,
    ) -> Result<Self, InvocationError> {
        let scopes: BTreeSet<String> = scopes.into_iter().map(Into::into).collect();
        if scopes.iter().any(|scope| {
            scope.is_empty()
                || scope
                    .chars()
                    .any(|ch| ch.is_control() || ch.is_whitespace())
        }) {
            return Err(InvocationError::InvalidScope);
        }
        Ok(Self(scopes))
    }

    pub fn contains(&self, scope: &str) -> bool {
        self.0.contains(scope)
    }

    pub fn iter(&self) -> impl ExactSizeIterator<Item = &str> {
        self.0.iter().map(String::as_str)
    }

    pub(super) fn intersection(&self, ceiling: &Self) -> Self {
        Self(self.0.intersection(&ceiling.0).cloned().collect())
    }

    fn declared(scopes: &[String]) -> Self {
        Self(scopes.iter().cloned().collect())
    }
}

/// The manifest section from which a subprocess was selected.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EntryKind {
    Action,
    Command,
    Event,
    Startup,
    Build,
}

/// A request to select a specific entry from an already validated manifest.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ManifestEntry<'a> {
    Action(&'a str),
    Event(&'a str),
    Startup(&'a str),
    /// A zero-based index in the manifest's build list.
    Build(usize),
}

/// Entry identity and scopes derived from immutable manifest declarations.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InvocationEntry {
    pub(super) plugin_id: PluginId,
    pub(super) kind: EntryKind,
    pub(super) name: String,
    pub(super) declared_scopes: ScopeSet,
}

impl InvocationEntry {
    pub(crate) fn plugin_id(&self) -> &PluginId {
        &self.plugin_id
    }

    /// Preserve the exact entry and scope declaration from a resolved action.
    pub fn for_resolved_action(action: &ResolvedAction) -> Self {
        Self {
            plugin_id: action.plugin_id().clone(),
            kind: EntryKind::Action,
            name: action.action_name().to_owned(),
            declared_scopes: ScopeSet::declared(action.declared_host_scopes()),
        }
    }

    /// Preserve the selected command and its declared host scopes.
    pub fn for_resolved_command(command: &ResolvedCommand) -> Self {
        Self {
            plugin_id: command.plugin_id().clone(),
            kind: EntryKind::Command,
            name: command.command().name.clone(),
            declared_scopes: ScopeSet::declared(&command.command().host_scopes),
        }
    }

    /// Bind a declared action or hook. Builds have no declared host scopes.
    pub fn for_manifest(
        manifest: &PluginManifest,
        entry: ManifestEntry<'_>,
    ) -> Result<Self, InvocationError> {
        let (kind, name, scopes) = match entry {
            ManifestEntry::Action(name) => {
                let action = manifest
                    .actions()
                    .iter()
                    .find(|action| action.name == name)
                    .ok_or(InvocationError::EntryNotDeclared)?;
                (
                    EntryKind::Action,
                    action.name.clone(),
                    ScopeSet::declared(&action.host_scopes),
                )
            }
            ManifestEntry::Event(name) => {
                let hook = manifest
                    .events()
                    .iter()
                    .find(|hook| hook.name == name)
                    .ok_or(InvocationError::EntryNotDeclared)?;
                (
                    EntryKind::Event,
                    hook.name.clone(),
                    ScopeSet::declared(&hook.host_scopes),
                )
            }
            ManifestEntry::Startup(name) => {
                let hook = manifest
                    .startup()
                    .iter()
                    .find(|hook| hook.name == name)
                    .ok_or(InvocationError::EntryNotDeclared)?;
                (
                    EntryKind::Startup,
                    hook.name.clone(),
                    ScopeSet::declared(&hook.host_scopes),
                )
            }
            ManifestEntry::Build(index) => {
                manifest
                    .build()
                    .get(index)
                    .ok_or(InvocationError::EntryNotDeclared)?;
                (
                    EntryKind::Build,
                    format!("build-{index}"),
                    ScopeSet::default(),
                )
            }
        };
        Ok(Self {
            plugin_id: manifest.id().clone(),
            kind,
            name,
            declared_scopes: scopes,
        })
    }
}
