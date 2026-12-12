//! Inventory of surface operations, plugin manifest entries and standalone tools.
use crate::ParityError;
use std::{collections::BTreeSet, fs, path::Path};

fn visit(dir: &Path, ids: &mut BTreeSet<String>) -> Result<(), ParityError> {
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let ty = entry.file_type()?;
        if ty.is_dir() {
            visit(&entry.path(), ids)?;
        } else if ty.is_file() && entry.file_name() == "noko-plugin.toml" {
            let text = fs::read_to_string(entry.path())?;
            let value: toml::Value = toml::from_str(&text)
                .map_err(|e| ParityError::Invalid(format!("{}: {e}", entry.path().display())))?;
            let plugin = value
                .get("id")
                .and_then(toml::Value::as_str)
                .ok_or_else(|| {
                    ParityError::Invalid(format!("missing plugin id: {}", entry.path().display()))
                })?;
            for key in ["actions", "commands", "events", "startup", "build"] {
                if let Some(items) = value.get(key) {
                    let items = items.as_array().ok_or_else(|| {
                        ParityError::Invalid(format!("invalid {key} in {}", entry.path().display()))
                    })?;
                    for (index, item) in items.iter().enumerate() {
                        if key == "build" {
                            let id = format!("plugin:{plugin}:hooks:build:{index}");
                            if !ids.insert(id.clone()) {
                                return Err(ParityError::Invalid(format!("duplicate {id}")));
                            }
                            continue;
                        }
                        let name =
                            item.get("name")
                                .and_then(toml::Value::as_str)
                                .ok_or_else(|| {
                                    ParityError::Invalid(format!(
                                        "missing {key} name in {}",
                                        entry.path().display()
                                    ))
                                })?;
                        let id = if key == "events" || key == "startup" {
                            format!("plugin:{plugin}:hooks:{key}:{name}")
                        } else {
                            format!("plugin:{plugin}:{key}:{name}")
                        };
                        if !ids.insert(id.clone()) {
                            return Err(ParityError::Invalid(format!("duplicate {id}")));
                        }
                    }
                }
            }
        }
    }
    Ok(())
}

/// Discover project crates as valid mapping targets without requiring a row per crate.
pub fn crate_ids(root: &Path) -> Result<BTreeSet<String>, ParityError> {
    fn walk(dir: &Path, ids: &mut BTreeSet<String>) -> Result<(), ParityError> {
        for entry in fs::read_dir(dir)? {
            let entry = entry?;
            let ty = entry.file_type()?;
            if ty.is_dir() {
                walk(&entry.path(), ids)?;
            } else if ty.is_file() && entry.file_name() == "Cargo.toml" {
                let text = fs::read_to_string(entry.path())?;
                let manifest: toml::Value = toml::from_str(&text).map_err(|e| {
                    ParityError::Invalid(format!("{}: {e}", entry.path().display()))
                })?;
                if let Some(name) = manifest
                    .get("package")
                    .and_then(|p| p.get("name"))
                    .and_then(toml::Value::as_str)
                {
                    ids.insert(format!("crate:{name}"));
                }
            }
        }
        Ok(())
    }
    let mut ids = BTreeSet::new();
    walk(&root.join("crates"), &mut ids)?;
    Ok(ids)
}

/// Discover all catalog operations, manifest entries, and bins/noko-* tools.
pub fn extract(root: &Path) -> Result<BTreeSet<String>, ParityError> {
    let mut ids = BTreeSet::new();
    for op in noko_surface::catalog() {
        ids.insert(format!("surface:{}", op.id));
    }
    visit(&root.join("crates/plugins"), &mut ids)?;
    for entry in fs::read_dir(root.join("bins"))? {
        let entry = entry?;
        let name = entry.file_name();
        let name = name.to_string_lossy();
        if entry.file_type()?.is_dir() && name.starts_with("noko-") && name != "noko-app" {
            ids.insert(format!("tool:{name}"));
        }
    }
    Ok(ids)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn discovers_manifest_lifecycle_hooks() {
        let dir = std::env::temp_dir().join(format!("noko-inventory-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(dir.join("crates/plugins/example")).unwrap();
        fs::create_dir_all(dir.join("bins")).unwrap();
        fs::write(dir.join("crates/plugins/example/noko-plugin.toml"), "id='sample'\n[[events]]\nname='relay'\n[[startup]]\nname='serve'\n[[build]]\nexecutable='build'\n").unwrap();
        let ids = extract(&dir).unwrap();
        assert!(ids.contains("plugin:sample:hooks:events:relay"));
        assert!(ids.contains("plugin:sample:hooks:startup:serve"));
        assert!(ids.contains("plugin:sample:hooks:build:0"));
        fs::remove_dir_all(dir).unwrap();
    }
}
