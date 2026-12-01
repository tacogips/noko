//! Trusted plugin identities supplied by the composition root.

use crate::model::PluginId;
use std::{collections::BTreeSet, path::PathBuf};
use thiserror::Error;

/// Host-approved built-in plugin identifiers.
#[derive(Debug, Clone, Default)]
pub struct PluginCatalog {
    pub allowed: BTreeSet<PluginId>,
}

/// Host-resolved manifest action, including integrity commitments.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedPluginAction {
    pub canonical_id: PluginId,
    pub package_id: String,
    pub action_name: String,
    pub version: String,
    pub integrity_digest: String,
    pub manifest_root: PathBuf,
    pub entrypoint: PathBuf,
    pub enabled: bool,
}

/// Exact identity authorized for later dispatch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AuthorizedPluginTarget {
    BuiltIn {
        canonical_id: PluginId,
    },
    ManifestAction {
        package_id: String,
        action_name: String,
        version: String,
        integrity_digest: String,
    },
}

/// Trusted entries provided by the host, with no discovery in the workflow crate.
pub struct ValidationContext<'a> {
    pub catalog: &'a PluginCatalog,
    pub actions: &'a [ResolvedPluginAction],
}

/// Plugin identity could not be bound unambiguously.
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum PluginBindingError {
    #[error("no enabled plugin action matches the requested identity and commitments")]
    Missing,
    #[error("multiple enabled plugin actions match the requested identity and commitments")]
    Ambiguous,
    #[error("plugin commitment must be a string")]
    InvalidCommitment,
}

/// Bind a plugin node using trusted host-supplied identities; non-plugin nodes return None.
pub fn bind_node_plugin(
    node: &crate::model::NodeKind,
    context: &ValidationContext<'_>,
) -> Result<Option<AuthorizedPluginTarget>, PluginBindingError> {
    let plugin = match node {
        crate::model::NodeKind::Plugin(plugin) => plugin,
        crate::model::NodeKind::Registry(registry) => match &registry.plugin {
            Some(plugin) => plugin,
            None => return Ok(None),
        },
        _ => return Ok(None),
    };
    let commitment = |key: &str| {
        plugin
            .attributes
            .get(key)
            .map(|value| value.as_str().ok_or(PluginBindingError::InvalidCommitment))
            .transpose()
    };
    let target = bind_plugin(
        &plugin.plugin_id,
        commitment("version")?,
        commitment("integrityDigest")?,
        context,
    )?;
    Ok(Some(target))
}

/// Bind a canonical plugin reference to an allowed built-in or one trusted manifest action.
pub fn bind_plugin(
    id: &PluginId,
    version: Option<&str>,
    digest: Option<&str>,
    context: &ValidationContext<'_>,
) -> Result<AuthorizedPluginTarget, PluginBindingError> {
    // The official web collector also has a built-in catalog name. A host
    // supplying its manifest action explicitly selects the confined process;
    // every other built-in retains the usual priority.
    let web_manifest = id.as_str() == "noko/web-collect"
        && context.actions.iter().any(|action| {
            action.enabled
                && action.canonical_id == *id
                && action.package_id == "web"
                && action.action_name == "collect"
        });
    if context.catalog.allowed.contains(id) && !web_manifest {
        return Ok(AuthorizedPluginTarget::BuiltIn {
            canonical_id: id.clone(),
        });
    }
    let mut matches = context.actions.iter().filter(|action| {
        action.enabled
            && ((web_manifest
                && action.canonical_id == *id
                && action.package_id == "web"
                && action.action_name == "collect")
                || id.as_str() == action.action_name
                || id.as_str() == format!("{}/{}", action.package_id, action.action_name))
            && version.is_none_or(|version| action.version == version)
            && digest.is_none_or(|digest| action.integrity_digest == digest)
    });
    let action = matches.next().ok_or(PluginBindingError::Missing)?;
    if matches.next().is_some() {
        return Err(PluginBindingError::Ambiguous);
    }
    Ok(AuthorizedPluginTarget::ManifestAction {
        package_id: action.package_id.clone(),
        action_name: action.action_name.clone(),
        version: action.version.clone(),
        integrity_digest: action.integrity_digest.clone(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn action_binding_checks_commitments_and_ambiguity() {
        let action = ResolvedPluginAction {
            canonical_id: PluginId::new("pkg/run").unwrap(),
            package_id: "pkg".into(),
            action_name: "run".into(),
            version: "1".into(),
            integrity_digest: "abc".into(),
            manifest_root: PathBuf::new(),
            entrypoint: PathBuf::new(),
            enabled: true,
        };
        let catalog = PluginCatalog::default();
        let id = PluginId::new("pkg/run").unwrap();
        let actions = vec![action.clone()];
        let context = ValidationContext {
            catalog: &catalog,
            actions: &actions,
        };
        let node: crate::model::NodeRef = serde_json::from_value(serde_json::json!({"id":"step", "kind":"plugin", "pluginId":"pkg/run", "version":"1", "integrityDigest":"abc"})).unwrap();
        assert!(matches!(
            bind_node_plugin(&node.kind, &context),
            Ok(Some(AuthorizedPluginTarget::ManifestAction { .. }))
        ));
        let bad: crate::model::NodeRef = serde_json::from_value(serde_json::json!({"id":"step", "kind":"plugin", "pluginId":"pkg/run", "integrityDigest":2})).unwrap();
        assert_eq!(
            bind_node_plugin(&bad.kind, &context),
            Err(PluginBindingError::InvalidCommitment)
        );
        assert!(bind_plugin(&id, Some("1"), Some("abc"), &context).is_ok());
        let mut disabled = action.clone();
        disabled.enabled = false;
        let disabled_actions = [disabled];
        assert_eq!(
            bind_plugin(
                &id,
                None,
                None,
                &ValidationContext {
                    catalog: &catalog,
                    actions: &disabled_actions
                }
            ),
            Err(PluginBindingError::Missing)
        );
        assert_eq!(
            bind_plugin(&id, Some("2"), None, &context),
            Err(PluginBindingError::Missing)
        );
        assert_eq!(
            bind_plugin(&id, None, Some("wrong"), &context),
            Err(PluginBindingError::Missing)
        );
        let duplicates = vec![action.clone(), action];
        assert_eq!(
            bind_plugin(
                &id,
                None,
                None,
                &ValidationContext {
                    catalog: &catalog,
                    actions: &duplicates
                }
            ),
            Err(PluginBindingError::Ambiguous)
        );
    }
}
