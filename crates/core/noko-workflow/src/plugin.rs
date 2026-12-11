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

/// Namespaces whose plugins Noko never provides (owner ruling D1-D13).
#[must_use]
pub fn is_unavailable_namespace(id: &PluginId) -> bool {
    id.as_str().starts_with("kaiba/")
}

/// Actionable diagnostic for a plugin that cannot be bound on this host.
#[must_use]
pub fn not_installed_message(id: &PluginId) -> String {
    if is_unavailable_namespace(id) {
        format!("plugin {id} is not installed (Noko does not provide kaiba/* plugins)")
    } else if matches!(
        id.as_str(),
        "noko/git-commit" | "noko/git-push" | "noko/git-publish-branch"
    ) {
        // Built in, but only a host that holds git authority may bind it.
        format!("plugin {id} is not installed (this host grants no git finalization authority)")
    } else {
        format!("plugin {id} is not installed")
    }
}

/// Bind a canonical plugin reference to an allowed built-in or one trusted manifest action.
pub fn bind_plugin(
    id: &PluginId,
    version: Option<&str>,
    digest: Option<&str>,
    context: &ValidationContext<'_>,
) -> Result<AuthorizedPluginTarget, PluginBindingError> {
    if is_unavailable_namespace(id) {
        return Err(PluginBindingError::Missing);
    }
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
                || (id.as_str().split_once('/').is_some_and(|(namespace, _)| {
                    !matches!(namespace, "noko" | "riela" | "vemna" | "kaiba" | "apple")
                }) && action.canonical_id == *id)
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
    fn not_installed_message_names_the_missing_authority() {
        let message = |id: &str| not_installed_message(&PluginId::new(id).unwrap());
        assert_eq!(message("acme/tool"), "plugin acme/tool is not installed");
        assert_eq!(
            message("noko/git-push"),
            "plugin noko/git-push is not installed (this host grants no git finalization authority)"
        );
    }
    #[test]
    fn workflow_validation_reports_uninstalled_plugins() {
        use crate::validate::{DefaultValidator, validate_raw_value};
        let workflow = |id: &str| serde_json::json!({"id":"demo", "nodes":[{"id":"n", "kind":"plugin", "pluginId":id}]});
        let issues = validate_raw_value(&workflow("kaiba/memory-recall")).unwrap_err();
        assert!(
            issues.iter().any(|issue| issue.code == "pluginNotInstalled"
                && issue
                    .message
                    .starts_with("plugin kaiba/memory-recall is not installed")),
            "{issues:?}"
        );
        let catalog = PluginCatalog::default();
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let definition = crate::model::WorkflowDefinition::materialize(
            serde_json::from_value(workflow("acme/tool")).unwrap(),
        )
        .unwrap();
        let issues = DefaultValidator.validate(definition, &context).unwrap_err();
        assert!(
            issues.iter().any(|issue| issue
                .message
                .starts_with("plugin acme/tool is not installed")),
            "{issues:?}"
        );
    }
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
