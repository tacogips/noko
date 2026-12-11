use super::files;
use crate::{ArchViolation, RuleId, violation};
use std::{fs, path::Path};

pub(super) fn check(root: &Path) -> anyhow::Result<Vec<ArchViolation>> {
    let mut out = Vec::new();
    let mut found = Vec::new();
    files(&root.join("crates/plugins"), &mut found)?;
    for path in found {
        let rel = path.strip_prefix(root)?;
        if path.file_name().is_some_and(|n| n == "noko-plugin.toml")
            && rel
                .strip_prefix("crates/plugins")?
                .components()
                .next()
                .is_some_and(|c| c.as_os_str().to_string_lossy().starts_with("apple"))
        {
            out.push(violation(
                RuleId::AppleWorkflowPlugin,
                rel,
                "Apple workflow plugin manifest",
            ));
        }
    }
    let rel = Path::new("packaging/homebrew/units.toml");
    if root.join(rel).is_file() {
        let doc: toml::Value = fs::read_to_string(root.join(rel))?.parse()?;
        if doc
            .get("units")
            .and_then(toml::Value::as_array)
            .is_some_and(|units| {
                units.iter().any(|u| {
                    u.get("plugin_dir")
                        .and_then(toml::Value::as_str)
                        .is_some_and(|p| {
                            Path::new(p)
                                .components()
                                .any(|c| c.as_os_str().to_string_lossy().starts_with("apple"))
                        })
                })
            })
        {
            out.push(violation(
                RuleId::AppleWorkflowPlugin,
                rel,
                "Apple plugin_dir in units catalog",
            ));
        }
    }
    Ok(out)
}
