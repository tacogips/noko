use super::{err, required, string};
use crate::composition::{
    Composition, execution::resolve, instances::store, session_store::LocalSessionStore,
};
use noko_graphql::{
    instance_views::{InstanceViewAction, InstanceViewSource},
    session_views::SessionViewError,
};
use noko_workflow::instance::configuration::{Configuration, Definition};
use serde_json::{Value, json};
use std::path::PathBuf;

pub(super) struct Instances {
    pub ctx: Composition,
    pub store: LocalSessionStore,
    pub home: PathBuf,
    pub cwd: PathBuf,
    pub profile_root: Option<PathBuf>,
}
fn redacted(def: &Definition) -> Result<Value, String> {
    let mut value = serde_json::to_value(def).map_err(|e| e.to_string())?;
    if let Some(config) = value
        .get_mut("configuration")
        .and_then(Value::as_object_mut)
    {
        config.insert(
            "environmentVariables".into(),
            json!(
                def.configuration
                    .environment_variables
                    .keys()
                    .collect::<Vec<_>>()
            ),
        );
        config.remove("environmentFilePath");
    }
    Ok(value)
}
impl Instances {
    fn view_inner(&self, action: InstanceViewAction, input: &Value) -> Result<Value, String> {
        let scope = string(input, "scope").unwrap_or("project");
        match action {
            InstanceViewAction::List => {
                let mut entries = store::list(&self.home, &self.cwd, scope)?;
                if let Some(workflow) = string(input, "workflow") {
                    entries.retain(|d| d.workflow_id == workflow);
                }
                Ok(Value::Array(
                    entries.iter().map(redacted).collect::<Result<_, _>>()?,
                ))
            }
            InstanceViewAction::Show => redacted(&store::get(
                &self.home,
                &self.cwd,
                required(input, "identity")?,
                scope,
            )?),
            InstanceViewAction::Delete => {
                let id = required(input, "identity")?;
                store::modify(&self.home, &self.cwd, id, scope, None, |old| {
                    old.ok_or("instance not found")?;
                    Ok(None)
                })?;
                Ok(json!({"identity":id,"removed":true}))
            }
            InstanceViewAction::Create | InstanceViewAction::Update => {
                let id = required(input, "identity")?;
                let workflow = string(input, "workflow");
                let workflow_scope = string(input, "workflowScope");
                if let Some(reference) = workflow {
                    let selected_scope = match workflow_scope {
                        Some("user") => Some(noko_store_sqlite::workflows::PackageScope::User),
                        Some("project") => {
                            Some(noko_store_sqlite::workflows::PackageScope::Project)
                        }
                        None | Some("auto") => None,
                        _ => return Err("invalid workflow scope".into()),
                    };
                    resolve::resolve_db_workflow(
                        &self.ctx,
                        &self.store,
                        reference,
                        selected_scope,
                        false,
                    )
                    .map_err(|e| e.to_string())?;
                }
                let patch: Configuration = input
                    .get("configuration")
                    .filter(|v| !v.is_null())
                    .map(|v| serde_json::from_value(v.clone()).map_err(|e| e.to_string()))
                    .transpose()?
                    .unwrap_or_default();
                let creating = matches!(action, InstanceViewAction::Create);
                let result =
                    store::modify(&self.home, &self.cwd, id, scope, workflow_scope, |old| {
                        if creating && old.is_some() {
                            return Err("instance already exists".into());
                        }
                        if !creating && old.is_none() {
                            return Err("instance not found".into());
                        }
                        let mut def = match old {
                            Some(d) => d,
                            None => Definition {
                                identity: id.into(),
                                workflow_id: workflow.ok_or("workflow is required")?.into(),
                                source_identity: None,
                                display_name: None,
                                configuration: Configuration::default(),
                            },
                        };
                        if let Some(workflow) = workflow {
                            def.workflow_id = if std::path::Path::new(workflow).exists()
                                || workflow.contains('/')
                            {
                                self.cwd.join(workflow).to_string_lossy().into_owned()
                            } else {
                                workflow.into()
                            };
                        }
                        if let Some(name) = string(input, "displayName") {
                            def.display_name = Some(name.into());
                        }
                        def.configuration = def.configuration.merge(&patch);
                        Ok(Some(def))
                    })?
                    .ok_or("instance not found")?;
                redacted(&result)
            }
        }
    }
}
impl InstanceViewSource for Instances {
    fn view(&self, action: InstanceViewAction, input: Value) -> Result<Value, SessionViewError> {
        crate::composition::instances::profile::scope_sync(self.profile_root.clone(), || {
            self.view_inner(action, &input)
        })
        .map_err(err)
    }
}
