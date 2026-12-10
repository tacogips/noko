//! Instance bindings for server-side execution.
use std::path::PathBuf;

use noko_graphql::execution::{ExecutionRejection, TrustedWorkflow};
use noko_server::builtin_execution::TrustedInstanceProvider;
use noko_workflow::instance::configuration::Configuration;

pub(crate) struct InstanceProvider {
    pub home: PathBuf,
    pub cwd: PathBuf,
}

fn invalid() -> ExecutionRejection {
    ExecutionRejection {
        code: "INVALID_EXECUTION".into(),
        message: "Invalid or unsupported instance configuration".into(),
    }
}

impl TrustedInstanceProvider for InstanceProvider {
    fn apply(
        &self,
        identity: &str,
        workflow: &mut TrustedWorkflow,
    ) -> Result<String, ExecutionRejection> {
        let configuration = if identity == "default" {
            Configuration::default()
        } else {
            let (definition, _, _) =
                super::store::get_with_path(&self.home, &self.cwd, identity, "all")
                    .map_err(|_| invalid())?;
            if definition.identity != identity
                || definition.workflow_id != workflow.definition.authored().id.as_str()
            {
                return Err(invalid());
            }
            definition.configuration
        };
        // The server cannot yet project these fields into its request-scoped
        // execution environment. Never silently discard them.
        let fields = [
            (
                "workingDirectory",
                configuration.working_directory.is_some(),
            ),
            (
                "environmentFilePath",
                configuration.environment_file_path.is_some(),
            ),
            (
                "environmentResolution",
                configuration.environment_resolution.is_some(),
            ),
            (
                "environmentVariables",
                !configuration.environment_variables.is_empty(),
            ),
            (
                "defaultVariables",
                !configuration.default_variables.is_empty(),
            ),
            (
                "nodePatches.executionBackend",
                configuration
                    .node_patches
                    .values()
                    .any(|p| p.execution_backend.is_some()),
            ),
            (
                "nodePatches.agentSandbox",
                configuration
                    .node_patches
                    .values()
                    .any(|p| p.agent_sandbox.is_some()),
            ),
            (
                "nodePatches.sandbox",
                configuration
                    .node_patches
                    .values()
                    .any(|p| p.sandbox.is_some()),
            ),
        ];
        let unsupported: Vec<_> = fields
            .into_iter()
            .filter_map(|(name, present)| present.then_some(name))
            .collect();
        if !unsupported.is_empty() {
            return Err(ExecutionRejection {
                code: "INVALID_EXECUTION".into(),
                message: format!(
                    "Unsupported instance configuration fields: {}",
                    unsupported.join(", ")
                ),
            });
        }
        let payloads = workflow
            .payloads
            .iter()
            .map(|(id, value)| (id.as_str().to_owned(), value.clone()))
            .collect();
        let patched =
            noko_workflow::instance::apply_node_patches(&configuration.node_patches, &payloads)
                .map_err(|_| invalid())?;
        workflow.payloads = patched
            .into_iter()
            .map(|(id, value)| {
                noko_workflow::model::NodeId::new(id)
                    .map(|id| (id, value))
                    .map_err(|_| invalid())
            })
            .collect::<Result<_, _>>()?;
        let value = serde_json::to_value(configuration).map_err(|_| invalid())?;
        Ok(noko_runner::runner::rerun::history::commitment(&value))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_workflow::{
        instance::configuration::Definition, model::WorkflowDefinition, validate::PluginCatalog,
    };

    fn workflow() -> TrustedWorkflow {
        TrustedWorkflow {
            name: "workflow".into(),
            definition: WorkflowDefinition::materialize(
                serde_json::from_value(serde_json::json!({
                    "id": "workflow", "nodes": [{"id":"start", "kind":"projection"}]
                }))
                .unwrap(),
            )
            .unwrap(),
            payloads: Default::default(),
            catalog: PluginCatalog::default(),
            actions: vec![],
            max_loop_iterations: 0,
        }
    }

    #[test]
    fn rejects_aliases_and_unapplied_configuration() {
        let root = tempfile::tempdir().unwrap();
        let root_path = root.path().canonicalize().unwrap();
        let home = root_path.join("home");
        let cwd = root_path.join("project");
        std::fs::create_dir_all(&home).unwrap();
        std::fs::create_dir_all(&cwd).unwrap();
        let provider = InstanceProvider { home, cwd };
        let mut definition = Definition {
            identity: "canonical".into(),
            workflow_id: "workflow".into(),
            source_identity: None,
            display_name: None,
            configuration: Configuration::default(),
        };
        let put = |definition: &Definition| {
            super::super::store::modify(
                &provider.home,
                &provider.cwd,
                "alias",
                "project",
                None,
                |_| Ok(Some(definition.clone())),
            )
            .unwrap();
        };
        put(&definition);
        assert!(provider.apply("alias", &mut workflow()).is_err());
        definition.identity = "alias".into();
        put(&definition);
        let digest = provider.apply("alias", &mut workflow()).unwrap();
        assert_eq!(digest.len(), 64);
        definition.configuration.node_patches.insert(
            "start".into(),
            noko_workflow::instance::NodePatch {
                model: Some("model-a".into()),
                ..Default::default()
            },
        );
        put(&definition);
        let mut patched = workflow();
        patched.payloads.insert(
            noko_workflow::model::NodeId::new("start").unwrap(),
            serde_json::json!({"nodeType":"agent"}),
        );
        let changed_digest = provider.apply("alias", &mut patched).unwrap();
        assert_ne!(digest, changed_digest);
        assert_eq!(
            patched.payloads.values().next().unwrap()["model"],
            "model-a"
        );
        definition.configuration.node_patches.clear();
        definition
            .configuration
            .default_variables
            .insert("x".into(), 1.into());
        put(&definition);
        let error = provider.apply("alias", &mut workflow()).unwrap_err();
        assert_eq!(error.code, "INVALID_EXECUTION");
        assert!(error.message.contains("defaultVariables"));
    }
}
