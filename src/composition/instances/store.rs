//! Owner-private instance definitions.
use noko_flock::{LockFile, LockMode};
use noko_fsafe::{OwnerCheck, PrivateDirOptions, ensure_private_dir, read_private, write_private};
use noko_workflow::instance::configuration::Definition;
use std::path::{Path, PathBuf};

fn directory(home: &Path, cwd: &Path, scope: &str) -> Result<PathBuf, String> {
    if let Some(root) = super::profile::current_root() {
        return match scope {
            "project" | "user" => Ok(root.join("instances").join(scope)),
            _ => Err("invalid instance scope".into()),
        };
    }
    match scope {
        "project" => Ok(cwd.join(".noko/instances")),
        "user" => Ok(home.join(".noko/instances")),
        _ => Err("invalid instance scope".into()),
    }
}
fn filename(identity: &str) -> Result<String, String> {
    if identity.is_empty()
        || !identity
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
        || matches!(identity, "." | "..")
    {
        return Err("invalid instance identity".into());
    }
    Ok(format!("{identity}.json"))
}
fn read_record(path: &Path) -> Result<(Definition, String), String> {
    let policy = OwnerCheck {
        want_dir: false,
        require_single_link: true,
        allowed_perm: Some(0o600),
    };
    let bytes = read_private(path, 4 * 1024 * 1024, &policy).map_err(|e| e.to_string())?;
    let mut value: serde_json::Value = serde_json::from_slice(&bytes).map_err(|e| e.to_string())?;
    let object = value.as_object_mut().ok_or("invalid instance record")?;
    let scope = match object.remove("workflowScope") {
        None => "auto".to_owned(),
        Some(serde_json::Value::String(scope))
            if matches!(scope.as_str(), "auto" | "project" | "user") =>
        {
            scope
        }
        _ => return Err("invalid stored workflow scope".into()),
    };
    let definition = serde_json::from_value(value).map_err(|e| e.to_string())?;
    Ok((definition, scope))
}
fn read(path: &Path) -> Result<Definition, String> {
    read_record(path).map(|(definition, _)| definition)
}
pub(crate) fn get(
    home: &Path,
    cwd: &Path,
    identity: &str,
    scope: &str,
) -> Result<Definition, String> {
    get_with_workflow_scope(home, cwd, identity, scope).map(|(definition, _)| definition)
}
pub(crate) fn get_with_workflow_scope(
    home: &Path,
    cwd: &Path,
    identity: &str,
    scope: &str,
) -> Result<(Definition, String), String> {
    get_with_path(home, cwd, identity, scope)
        .map(|(definition, workflow_scope, _)| (definition, workflow_scope))
}
pub(crate) fn get_with_path(
    home: &Path,
    cwd: &Path,
    identity: &str,
    scope: &str,
) -> Result<(Definition, String, PathBuf), String> {
    let file = filename(identity)?;
    let scopes: &[&str] = if scope == "all" {
        &["project", "user"]
    } else {
        std::slice::from_ref(&scope)
    };
    for scope in scopes {
        let path = directory(home, cwd, scope)?.join(&file);
        match std::fs::symlink_metadata(&path) {
            Ok(_) => {
                let (definition, workflow_scope) = read_record(&path)?;
                return Ok((definition, workflow_scope, path));
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e.to_string()),
        }
    }
    Err("instance not found".into())
}
pub(crate) fn list(home: &Path, cwd: &Path, scope: &str) -> Result<Vec<Definition>, String> {
    let scopes: &[&str] = if scope == "all" {
        &["project", "user"]
    } else {
        std::slice::from_ref(&scope)
    };
    let mut result = std::collections::BTreeMap::new();
    for scope in scopes {
        let entries = match std::fs::read_dir(directory(home, cwd, scope)?) {
            Ok(entries) => entries,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
            Err(e) => return Err(e.to_string()),
        };
        for entry in entries {
            let path = entry.map_err(|e| e.to_string())?.path();
            if path.extension().is_some_and(|v| v == "json") {
                let definition = read(&path)?;
                result
                    .entry(definition.identity.clone())
                    .or_insert(definition);
            }
        }
    }
    Ok(result.into_values().collect())
}
pub(crate) fn modify<F>(
    home: &Path,
    cwd: &Path,
    identity: &str,
    scope: &str,
    workflow_scope: Option<&str>,
    operation: F,
) -> Result<Option<Definition>, String>
where
    F: FnOnce(Option<Definition>) -> Result<Option<Definition>, String>,
{
    let dir = directory(home, cwd, scope)?;
    let path = dir.join(filename(identity)?);
    ensure_private_dir(&dir, &PrivateDirOptions::default()).map_err(|e| e.to_string())?;
    let lock = LockFile::open(&dir.join(".lock")).map_err(|e| e.to_string())?;
    lock.lock(LockMode::Exclusive).map_err(|e| e.to_string())?;
    let existing = match std::fs::symlink_metadata(&path) {
        Ok(_) => Some(read_record(&path)?),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
        Err(e) => return Err(e.to_string()),
    };
    let old_scope = existing
        .as_ref()
        .map(|(_, scope)| scope.as_str())
        .unwrap_or("auto");
    let selected_scope = workflow_scope.unwrap_or(old_scope).to_owned();
    let result = operation(existing.map(|(definition, _)| definition))?;
    if let Some(definition) = &result {
        let mut value = serde_json::to_value(definition).map_err(|e| e.to_string())?;
        value
            .as_object_mut()
            .ok_or("invalid instance record")?
            .insert("workflowScope".into(), selected_scope.into());
        let bytes = serde_json::to_vec_pretty(&value).map_err(|e| e.to_string())?;
        write_private(&path, &bytes).map_err(|e| e.to_string())?;
    } else {
        std::fs::remove_file(path).map_err(|e| e.to_string())?;
    }
    Ok(result)
}
