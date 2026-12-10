//! Operator opt-in git authority for local runs. Off unless the operator asks.
use super::build::BuildError;
use crate::composition::Composition;
use noko_server::builtin_execution::{LocalGitGrant, LocalGitRequest, WorkflowGrants};
use noko_workflow::model::{NodeKind, WorkflowDefinition, WorkflowId};
use serde_json::Value;
use std::path::Path;

const COMMIT: &str = "noko/git-commit";
const PUSH: &str = "noko/git-push";

/// The operator's explicit choices; workflow content cannot set them.
#[derive(Default, Clone, Copy)]
pub(crate) struct GitOptIn {
    pub commit: bool,
    pub push: bool,
    /// Tests push to a local bare repository instead of a network remote.
    #[cfg(test)]
    pub allow_local_remotes: bool,
    /// Tests slow commit plumbing with these hooks.
    #[cfg(test)]
    pub test_hooks: Option<&'static Path>,
}

impl GitOptIn {
    pub(crate) fn operator(commit: bool, push: bool) -> Self {
        Self {
            commit,
            push,
            #[cfg(test)]
            allow_local_remotes: false,
            #[cfg(test)]
            test_hooks: None,
        }
    }
}

/// The composed grant and the add-ons it makes available.
#[derive(Default)]
pub(super) struct GitAuthority {
    grant: Option<LocalGitGrant>,
    plugins: Vec<&'static str>,
}

impl GitAuthority {
    pub(super) fn plugins(&self) -> &[&'static str] {
        &self.plugins
    }

    pub(super) fn apply(&self, grants: &mut WorkflowGrants) -> Result<(), BuildError> {
        let Some(grant) = &self.grant else {
            return Ok(());
        };
        grants.local_git = Some(grant.clone());
        grants.caller_ceiling = noko_plugin::invocation::ScopeSet::new(
            grants
                .caller_ceiling
                .iter()
                .chain(self.plugins.iter().copied()),
        )
        .map_err(|error| BuildError::Usage(error.to_string()))?;
        Ok(())
    }
}

/// Require the opt-in and the authored `allow*` flag for each git add-on node,
/// then admit the working directory when the operator enabled commit.
pub(super) async fn compose(
    ctx: &Composition,
    app_root: &Path,
    working_dir: &Path,
    workflow: &WorkflowId,
    definition: &WorkflowDefinition,
    opt_in: GitOptIn,
) -> Result<GitAuthority, BuildError> {
    let usage = |message: String| Err(BuildError::Usage(message));
    let mut uses_git = false;
    let authored = definition.authored();
    for node in authored.nodes.iter().chain(&authored.node_registry) {
        let plugin = match &node.kind {
            NodeKind::Plugin(plugin) => Some(plugin),
            NodeKind::Registry(registry) => registry.plugin.as_ref(),
            _ => None,
        };
        let Some(plugin) = plugin else { continue };
        let (enabled, flag, allow) = match plugin.plugin_id.as_str() {
            COMMIT => (opt_in.commit, "--allow-git-commit", "allowCommit"),
            PUSH => (
                opt_in.commit && opt_in.push,
                "--allow-git-commit --allow-git-push",
                "allowPush",
            ),
            _ => continue,
        };
        let name = plugin.plugin_id.as_str();
        if !enabled {
            return usage(format!(
                "node {}: {name} needs an operator opt-in that is off by default: rerun with {flag}",
                node.id.as_str()
            ));
        }
        let config = plugin.attributes.get("config");
        if config.and_then(|config| config.get(allow)) != Some(&Value::Bool(true)) {
            return usage(format!(
                "node {}: {name} requires config.{allow}=true",
                node.id.as_str()
            ));
        }
        uses_git = true;
    }
    if !uses_git {
        return Ok(GitAuthority::default());
    }
    #[cfg(test)]
    let allow_local_remotes = opt_in.allow_local_remotes;
    #[cfg(not(test))]
    let allow_local_remotes = false;
    #[cfg(test)]
    let test_hooks = opt_in.test_hooks.map(Path::to_path_buf);
    #[cfg(not(test))]
    let test_hooks = None;
    let grant = LocalGitGrant::prepare(LocalGitRequest {
        workflow: workflow.as_str(),
        working_dir,
        app_root,
        environment: ctx
            .env
            .iter()
            .map(|(key, value)| (key.clone(), value.clone()))
            .collect(),
        allow_push: opt_in.push,
        allow_local_remotes,
        test_hooks,
    })
    .await
    .map_err(|error| BuildError::Usage(error.to_string()))?;
    for helper in grant.refused_credential_helpers() {
        eprintln!(
            "an HTTPS git push that this credential helper applies to will be refused: {helper}"
        );
    }
    let mut plugins = vec![COMMIT];
    if opt_in.push {
        plugins.push(PUSH);
    }
    Ok(GitAuthority {
        grant: Some(grant),
        plugins,
    })
}
