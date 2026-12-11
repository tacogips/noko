//! Strict partial inventory parsers. Their results cannot authorize cutover until
//! every source family has a complete parser.
use crate::AuditError;
use std::{fs, path::Path};

fn markdown_files(root: &Path, prefix: &str) -> Result<Vec<String>, AuditError> {
    let mut ids = Vec::new();
    let entries = fs::read_dir(root).map_err(|e| AuditError(format!("{}: {e}", root.display())))?;
    for entry in entries {
        let entry = entry.map_err(|e| AuditError(e.to_string()))?;
        let ty = entry.file_type().map_err(|e| AuditError(e.to_string()))?;
        let path = entry.path();
        if path.extension().is_some_and(|ext| ext == "md") {
            if !ty.is_file() {
                return Err(AuditError(format!(
                    "non-regular inventory file: {}",
                    path.display()
                )));
            }
            let text = fs::read_to_string(&path)
                .map_err(|e| AuditError(format!("{}: {e}", path.display())))?;
            if text.trim().is_empty() {
                return Err(AuditError(format!("empty inventory: {}", path.display())));
            }
            let name = path
                .file_name()
                .and_then(|x| x.to_str())
                .ok_or_else(|| AuditError(format!("invalid inventory path: {}", path.display())))?;
            ids.push(format!("{prefix}:{name}"));
            if prefix == "vemna-reference" {
                let headings = reference_headings(name, &text)?;
                ids.extend(headings);
            }
        }
    }
    if ids.is_empty() {
        return Err(AuditError(format!(
            "no markdown inventory in {}",
            root.display()
        )));
    }
    ids.sort();
    Ok(ids)
}
fn reference_headings(name: &str, text: &str) -> Result<Vec<String>, AuditError> {
    let mut headings: Vec<String> = text
        .lines()
        .filter_map(|line| {
            line.strip_prefix("#### ")
                .or_else(|| line.strip_prefix("### "))
        })
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .map(|line| format!("vemna-feature:{name}:{line}"))
        .collect();
    if headings.is_empty() {
        headings = text
            .lines()
            .filter_map(|line| line.strip_prefix("## "))
            .map(str::trim)
            .filter(|line| !line.is_empty())
            .map(|line| format!("vemna-feature:{name}:{line}"))
            .collect();
    }
    if headings.is_empty() {
        return Err(AuditError(format!("no reference headings: {name}")));
    }
    Ok(headings)
}
pub(crate) fn partial_vemna_inventory(root: &Path) -> Result<Vec<String>, AuditError> {
    let mut ids = markdown_files(
        &root.join("design-docs/references/riela-source"),
        "vemna-reference",
    )?;
    for scope in ["active", "completed"] {
        ids.extend(markdown_files(
            &root.join("impl-plans").join(scope),
            &format!("vemna-plan:{scope}"),
        )?);
    }
    Ok(ids)
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn nested_component_headings_are_retained_and_missing_rejected() {
        let ids = reference_headings(
            "app-web.md",
            "## Components\n### A. Host\n#### A4. Listener\n",
        )
        .expect("headings");
        assert!(ids.iter().any(|id| id.contains("A4. Listener")));
        assert!(reference_headings("empty.md", "no headings").is_err());
    }
    #[test]
    fn missing_inventory_is_an_error() {
        assert!(partial_vemna_inventory(Path::new("/missing-noko-audit-inventory")).is_err());
    }
    #[test]
    fn markdown_inventory_rejects_empty_files() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../target")
            .join(format!("noko-audit-inventory-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).expect("fixture directory");
        fs::write(root.join("one.md"), "").expect("fixture file");
        assert!(markdown_files(&root, "test").is_err());
        fs::write(root.join("one.md"), "# source\n").expect("fixture file");
        assert_eq!(
            markdown_files(&root, "test").expect("inventory"),
            ["test:one.md"]
        );
        fs::remove_dir_all(root).expect("remove fixture");
    }
}

/// Parse the top-level target declarations of a pinned Swift package manifest.
/// A declaration with an unrecognized shape is rejected rather than skipped.
pub(crate) fn package_targets(source: &str) -> Result<Vec<String>, AuditError> {
    let body = source
        .split_once("  targets: [")
        .ok_or_else(|| AuditError("missing Package.swift targets".into()))?
        .1;
    let mut ids = Vec::new();
    let mut pending = false;
    let mut ended = false;
    for line in body.lines() {
        if line.starts_with("  ]") {
            ended = true;
            break;
        }
        if line.starts_with("    .") {
            let declaration = line.trim_start();
            let production = [".target(", ".systemLibrary(", ".executableTarget("];
            if declaration.starts_with(".testTarget(") {
                pending = false;
                continue;
            }
            if !production.iter().any(|kind| declaration.starts_with(kind)) {
                return Err(AuditError(format!(
                    "unknown top-level package declaration: {declaration}"
                )));
            }
            if pending {
                return Err(AuditError("target declaration missing name".into()));
            }
            pending = true;
        }
        if pending && let Some((_, rest)) = line.split_once("name: \"") {
            let name = rest
                .split_once('"')
                .ok_or_else(|| AuditError("unterminated package target name".into()))?
                .0;
            if name.is_empty()
                || !name
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
            {
                return Err(AuditError("invalid package target name".into()));
            }
            let id = format!("subsystem:{name}");
            if ids.contains(&id) {
                return Err(AuditError(format!("duplicate package target {name}")));
            }
            ids.push(id);
            pending = false;
        }
    }
    if !ended || pending || ids.is_empty() {
        return Err(AuditError("incomplete package target inventory".into()));
    }
    Ok(ids)
}
/// The explicit raw-value voice enum supplies both voice leaf commands.
pub(crate) fn voice_commands(source: &str) -> Result<Vec<String>, AuditError> {
    let body = source
        .split_once("enum VoiceClientAction:")
        .ok_or_else(|| AuditError("missing voice enum".into()))?
        .1;
    let body = body
        .split_once('{')
        .ok_or_else(|| AuditError("malformed voice enum".into()))?
        .1;
    let body = body
        .split_once('}')
        .ok_or_else(|| AuditError("unterminated voice enum".into()))?
        .0;
    let mut ids = Vec::new();
    for line in body.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with("//") {
            continue;
        }
        if line == "static var allRawValues: [String] { allCases.map(\\.rawValue)" {
            continue;
        }
        let name = line
            .strip_prefix("case ")
            .ok_or_else(|| AuditError("unsupported voice enum declaration".into()))?;
        if name.is_empty() || !name.chars().all(|c| c.is_ascii_lowercase()) {
            return Err(AuditError("unsupported voice enum case".into()));
        }
        let id = format!("cli:voice {name}");
        if ids.contains(&id) {
            return Err(AuditError("duplicate voice enum case".into()));
        }
        ids.push(id);
    }
    if ids.is_empty() {
        return Err(AuditError("empty voice enum".into()));
    }
    Ok(ids)
}
#[cfg(test)]
mod source_tests {
    use super::*;
    #[test]
    fn package_declarations_exclude_nested_and_test_targets() {
        let s = "  targets: [\n    .target(\n      name: \"Core\",\n      dependencies: [.target(name: \"Nested\")]\n    ),\n    .systemLibrary(name: \"Shim\"),\n    .testTarget(name: \"Tests\")\n  ]\n";
        assert_eq!(
            package_targets(s).expect("targets"),
            ["subsystem:Core", "subsystem:Shim"]
        );
        assert!(package_targets(&s.replace(".systemLibrary", ".futureTarget")).is_err());
        assert!(package_targets(&s.replace("name: \"Core\"", "name: \"\"")).is_err());
    }
    #[test]
    fn voice_leaves_and_malformed_cases() {
        let s = "enum VoiceClientAction: String {\n case listen\n case devices\n}";
        assert_eq!(
            voice_commands(s).expect("voice"),
            ["cli:voice listen", "cli:voice devices"]
        );
        assert!(voice_commands(&s.replace("case devices", "case devices = \"x\"")).is_err());
        assert!(voice_commands("enum VoiceClientAction: String {").is_err());
    }
}
