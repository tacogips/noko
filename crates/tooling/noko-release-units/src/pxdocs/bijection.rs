use super::PxDocsError;
use crate::manifest::Unit;
use std::{collections::BTreeSet, path::Path};

/// Checks that command pages and release binaries correspond.
pub fn doc_bijection(units: &[Unit], docs_dir: &Path) -> Result<(), Vec<PxDocsError>> {
    let binaries: BTreeSet<_> = units
        .iter()
        .flat_map(|unit| unit.binaries.iter().map(String::as_str))
        .collect();
    let mut errors = Vec::new();
    let commands = docs_dir.join("commands");
    // Phase 8 cask exemption: implementation plan line 83, D-P10-NOKOAPP.
    for binary in binaries.iter().filter(|name| **name != "noko-app") {
        let file = commands.join(format!("{binary}.md"));
        if !file.is_file() {
            errors.push(PxDocsError {
                file,
                line: 1,
                message: "missing command page".into(),
            });
        }
    }
    match std::fs::read_dir(&commands) {
        Ok(entries) => {
            for entry in entries {
                match entry {
                    Ok(entry) => {
                        let file = entry.path();
                        if file.extension().is_some_and(|ext| ext == "md")
                            && file
                                .file_stem()
                                .and_then(|s| s.to_str())
                                .is_none_or(|stem| !binaries.contains(stem))
                        {
                            errors.push(PxDocsError {
                                file,
                                line: 1,
                                message: "page has no catalog binary".into(),
                            });
                        }
                    }
                    Err(error) => errors.push(PxDocsError {
                        file: commands.clone(),
                        line: 1,
                        message: error.to_string(),
                    }),
                }
            }
        }
        Err(error) => errors.push(PxDocsError {
            file: commands,
            line: 1,
            message: error.to_string(),
        }),
    }
    for file in [
        docs_dir.join("README.md"),
        docs_dir.join("ai-agents.md"),
        docs_dir
            .parent()
            .unwrap_or(docs_dir)
            .join("CONTRIBUTING.md"),
    ] {
        if !file.is_file() {
            errors.push(PxDocsError {
                file,
                line: 1,
                message: "required document missing".into(),
            });
        }
    }
    if errors.is_empty() {
        Ok(())
    } else {
        Err(errors)
    }
}
