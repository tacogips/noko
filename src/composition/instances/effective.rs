//! Resolve and persist local instance configuration without reading process environment.
use super::store;
use noko_workflow::instance::configuration::{Configuration, Definition};
use std::path::{Path, PathBuf};

/// Resolve project first, then user, unless a scope is explicitly selected.
pub(crate) fn resolve_base_instance(
    home: &Path,
    cwd: &Path,
    identity: &str,
    workflow_id: &str,
    scope: Option<&str>,
) -> Result<Option<(Definition, PathBuf)>, String> {
    if identity == "default" {
        return Ok(None);
    }
    let (definition, _, path) = store::get_with_path(home, cwd, identity, scope.unwrap_or("all"))
        .map_err(|e| {
        if e == "instance not found" {
            "INSTANCE_NOT_FOUND: instance not found".to_owned()
        } else {
            e
        }
    })?;
    if definition.workflow_id != workflow_id {
        return Err("INSTANCE_WORKFLOW_MISMATCH: instance belongs to a different workflow".into());
    }
    Ok(Some((definition, path)))
}

/// Combine stored configuration with later command-line overrides.
pub(crate) fn merge(base: Option<&Definition>, cli: &Configuration) -> Configuration {
    base.map_or_else(Configuration::default, |d| d.configuration.clone())
        .merge(cli)
}

/// Save a configuration, retaining env-file paths instead of resolved file values.
pub(crate) fn save_effective(
    home: &Path,
    cwd: &Path,
    identity: &str,
    scope: &str,
    workflow_id: &str,
    configuration: &Configuration,
) -> Result<(), String> {
    if identity == "default" {
        return Err("cannot save the default instance".into());
    }
    if !matches!(scope, "project" | "user") {
        return Err("instance scope must be project or user".into());
    }
    let definition = Definition {
        identity: identity.to_owned(),
        workflow_id: workflow_id.to_owned(),
        source_identity: None,
        display_name: None,
        configuration: configuration.clone(),
    };
    store::modify(home, cwd, identity, scope, None, |_| Ok(Some(definition)))?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn save_resolve_scope_and_merge() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().canonicalize().unwrap();
        let home = path.join("home");
        let cwd = path.join("project");
        std::fs::create_dir_all(&home).unwrap();
        std::fs::create_dir_all(&cwd).unwrap();
        let mut base = Configuration::default();
        base.default_variables.insert("key".into(), json!("base"));
        base.environment_file_path = Some("secrets.env".into());
        save_effective(&home, &cwd, "demo", "user", "workflow", &base).unwrap();
        let resolved = resolve_base_instance(&home, &cwd, "demo", "workflow", None)
            .unwrap()
            .unwrap();
        let mut cli = Configuration::default();
        cli.default_variables.insert("key".into(), json!("cli"));
        let merged = merge(Some(&resolved.0), &cli);
        assert_eq!(merged.default_variables["key"], "cli");
        assert_eq!(merged.environment_file_path.as_deref(), Some("secrets.env"));
        assert!(
            resolve_base_instance(&home, &cwd, "default", "workflow", None)
                .unwrap()
                .is_none()
        );
        assert!(
            resolve_base_instance(&home, &cwd, "demo", "other", None)
                .unwrap_err()
                .contains("INSTANCE_WORKFLOW_MISMATCH")
        );
        assert!(
            resolve_base_instance(&home, &cwd, "demo", "workflow", Some("project"))
                .unwrap_err()
                .contains("INSTANCE_NOT_FOUND")
        );
    }
}
