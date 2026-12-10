//! Add scenario mappings from independent, per-area inventory overlays.
use crate::{CaseId, DifferenceId, InventoryRow, ParityError};
use serde::Deserialize;
use std::{
    collections::BTreeSet,
    path::{Path, PathBuf},
};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Overlay {
    #[serde(default)]
    mapping: Vec<Mapping>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Mapping {
    id: String,
    scenarios: Vec<CaseId>,
    #[serde(default)]
    difference: Option<DifferenceId>,
}

/// A diagnostic can identify the specific mapping that failed validation.
pub struct OverlayDiagnostic {
    pub message: String,
    pub row_id: Option<String>,
}

/// A file's mappings and diagnostics, retained even when another file fails.
pub struct OverlayFile {
    pub path: PathBuf,
    pub row_ids: BTreeSet<String>,
    pub errors: Vec<OverlayDiagnostic>,
}

/// Load each overlay independently and retain its source and row associations.
pub fn merge_diagnostics(
    rows: &mut [InventoryRow],
    directory: &Path,
) -> Result<Vec<OverlayFile>, ParityError> {
    let entries = match std::fs::read_dir(directory) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(vec![]),
        Err(error) => return Err(error.into()),
    };
    let mut paths = entries
        .map(|entry| entry.map(|e| e.path()))
        .collect::<Result<Vec<_>, _>>()?;
    paths.sort();
    let mut result = Vec::new();
    for path in paths
        .into_iter()
        .filter(|p| p.extension().is_some_and(|e| e == "toml"))
    {
        let mut file = OverlayFile {
            path: path.clone(),
            row_ids: BTreeSet::new(),
            errors: Vec::new(),
        };
        let text = match std::fs::read_to_string(&path) {
            Ok(text) => text,
            Err(error) => {
                file.errors.push(OverlayDiagnostic {
                    message: format!("{}: {error}", path.display()),
                    row_id: None,
                });
                result.push(file);
                continue;
            }
        };
        // Recover declared IDs even if another field is malformed, to scope diagnostics.
        for line in text.lines() {
            if let Some((key, value)) = line.split_once('=')
                && key.trim() == "id"
            {
                let value = value.trim().split('#').next().unwrap_or("").trim();
                if value.len() >= 2
                    && ((value.starts_with('\'') && value.ends_with('\''))
                        || (value.starts_with('"') && value.ends_with('"')))
                {
                    file.row_ids.insert(value[1..value.len() - 1].to_owned());
                }
            }
        }
        match toml::from_str::<Overlay>(&text) {
            Ok(overlay) => {
                for mapping in overlay.mapping {
                    file.row_ids.insert(mapping.id.clone());
                    if let Some(row) = rows.iter_mut().find(|row| row.id.0 == mapping.id) {
                        if let Some(difference) = mapping.difference {
                            if row
                                .difference
                                .as_ref()
                                .is_some_and(|existing| existing != &difference)
                            {
                                file.errors.push(OverlayDiagnostic {
                                    message: format!(
                                        "{}: conflicting difference for row {}",
                                        path.display(),
                                        mapping.id
                                    ),
                                    row_id: Some(mapping.id.clone()),
                                });
                            } else {
                                row.difference = Some(difference);
                            }
                        }
                        let mut seen: BTreeSet<_> =
                            row.scenarios.iter().map(|id| id.0.clone()).collect();
                        for scenario in mapping.scenarios {
                            if seen.insert(scenario.0.clone()) {
                                row.scenarios.push(scenario);
                            }
                        }
                    } else {
                        file.errors.push(OverlayDiagnostic {
                            message: format!(
                                "{}: unknown inventory overlay row {}",
                                path.display(),
                                mapping.id
                            ),
                            row_id: Some(mapping.id),
                        });
                    }
                }
            }
            Err(error) => file.errors.push(OverlayDiagnostic {
                message: format!("{}: invalid overlay: {error}", path.display()),
                row_id: None,
            }),
        }
        result.push(file);
    }
    Ok(result)
}

/// Merge overlays and return all file-tagged failures.
pub fn merge(rows: &mut [InventoryRow], directory: &Path) -> Result<(), ParityError> {
    let errors: Vec<_> = merge_diagnostics(rows, directory)?
        .into_iter()
        .flat_map(|f| f.errors.into_iter().map(|e| e.message))
        .collect();
    if errors.is_empty() {
        Ok(())
    } else {
        Err(ParityError::Invalid(errors.join("\n")))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn merges_difference_and_rejects_conflicts() {
        let home = crate::sandbox::IsolatedHome::new(false).unwrap();
        let dir = home.path("project/maps");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(
            dir.join("a.toml"),
            "[[mapping]]\nid='surface:example'\nscenarios=['case']\ndifference='DIFF-A'\n",
        )
        .unwrap();
        std::fs::write(
            dir.join("b.toml"),
            "[[mapping]]\nid='surface:example'\nscenarios=[]\ndifference='DIFF-B'\n",
        )
        .unwrap();
        let mut rows = crate::inventory::draft(["surface:example".to_owned()]);
        let files = merge_diagnostics(&mut rows, &dir).unwrap();
        assert_eq!(rows[0].difference.as_ref().unwrap().0, "DIFF-A");
        assert!(
            files[1].errors[0]
                .message
                .contains("conflicting difference")
        );
    }
    #[test]
    fn independent_files_preserve_diagnostics_and_valid_mappings() {
        let home = crate::sandbox::IsolatedHome::new(false).unwrap();
        let dir = home.path("project/maps");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("bad.toml"), "[[mapping]]\nid='surface:example'\n").unwrap();
        std::fs::write(dir.join("good.toml"), "[[mapping]]\nid='surface:example'\nscenarios=['feat-one']\n[[mapping]]\nid='missing'\nscenarios=[]\n").unwrap();
        let mut rows = crate::inventory::draft(["surface:example".to_owned()]);
        let files = merge_diagnostics(&mut rows, &dir).unwrap();
        assert_eq!(files.len(), 2);
        assert!(files[0].errors[0].message.contains("bad.toml"));
        assert!(files[0].row_ids.contains("surface:example"));
        assert!(files[1].errors[0].message.contains("good.toml"));
        assert_eq!(rows[0].scenarios[0].0, "feat-one");
    }
}
