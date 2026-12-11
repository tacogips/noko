use super::*;
use noko_parity::coverage::{self, CoverageInput};

fn patterns(value: Option<&str>) -> Result<Vec<&str>> {
    let result: Vec<_> = value
        .map(|v| v.split(',').map(str::trim).collect())
        .unwrap_or_default();
    if result.iter().any(|v| v.is_empty()) {
        return Err(invalid("empty filter component"));
    }
    Ok(result)
}
fn matches_any(patterns: &[&str], value: &str) -> bool {
    patterns
        .iter()
        .any(|p| matches(p.as_bytes(), value.as_bytes()))
}
fn area(path: &Path) -> Option<&str> {
    path.file_stem().and_then(|s| s.to_str())
}

fn selected_row(
    row: &InventoryRow,
    row_patterns: &[&str],
    area_ids: &BTreeSet<String>,
    area_cases: &BTreeSet<String>,
    filter_rows: bool,
    filter_area: bool,
) -> bool {
    (!filter_rows || matches_any(row_patterns, &row.id.0))
        && (!filter_area
            || area_ids.contains(&row.id.0)
            || row.scenarios.iter().any(|c| area_cases.contains(&c.0)))
}

fn mapping_selected(
    id: &str,
    row_patterns: &[&str],
    area_ids: &BTreeSet<String>,
    selected_ids: &BTreeSet<&str>,
    filter_rows: bool,
    filter_area: bool,
) -> bool {
    (!filter_rows || matches_any(row_patterns, id))
        && (!filter_area || area_ids.contains(id) || selected_ids.contains(id))
}

fn contains_id(text: &str, id: &str) -> bool {
    text.split(|c: char| !c.is_ascii_alphanumeric() && c != '-' && c != '_')
        .any(|token| token == id)
}

fn difference_selected(difference: &Difference, selected: &[InventoryRow]) -> bool {
    selected.iter().any(|row| {
        row.difference.as_ref() == Some(&difference.id)
            || row
                .scenarios
                .iter()
                .any(|case| difference.case_ids.contains(case))
    })
}

fn difference_files(
    base: &Path,
    dir: &Path,
    selected: &[InventoryRow],
    filtered: bool,
    areas: &[&str],
    filter_rows: bool,
    errors: &mut Vec<String>,
) -> Result<Vec<Difference>> {
    let mut paths = vec![base.to_path_buf()];
    files(dir, &mut paths)?;
    paths.sort();
    let mut all = Vec::new();
    let mut seen = BTreeMap::<String, PathBuf>::new();
    for path in paths {
        let text = match fs::read_to_string(&path) {
            Ok(text) => text,
            Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
            Err(e) => {
                errors.push(format!("{}: {e}", path.display()));
                continue;
            }
        };
        match toml::from_str::<Differences>(&text) {
            Ok(data) => {
                for difference in data.difference {
                    if filtered && !difference_selected(&difference, selected) {
                        continue;
                    }
                    if let Some(first) = seen.get(&difference.id.0) {
                        errors.push(format!(
                            "{}: duplicate difference {} (first in {})",
                            path.display(),
                            difference.id.0,
                            first.display()
                        ));
                    } else {
                        seen.insert(difference.id.0.clone(), path.clone());
                        all.push(difference);
                    }
                }
            }
            Err(e) => {
                let related = !filtered
                    || (path == base)
                    || (!filter_rows && area(&path).is_some_and(|a| areas.contains(&a)))
                    || selected
                        .iter()
                        .filter_map(|r| r.difference.as_ref())
                        .any(|id| contains_id(&text, &id.0));
                let message = format!("{}: invalid difference overlay: {e}", path.display());
                if related {
                    errors.push(message);
                } else {
                    eprintln!("warning: {message}");
                }
            }
        }
    }
    Ok(all)
}

pub(super) fn run(
    run: Option<&str>,
    row_filter: Option<&str>,
    area_filter: Option<&str>,
    vemna_root: Option<&Path>,
    path: &std::ffi::OsStr,
) -> Result<()> {
    let row_patterns = patterns(row_filter)?;
    let areas = patterns(area_filter)?;
    let filtered = row_filter.is_some() || area_filter.is_some();
    let mut rows = Vec::new();
    for name in ["features", "plugins"] {
        let file = format!("testdata/parity/inventory/{name}.toml");
        rows.extend(toml::from_str::<Rows>(&fs::read_to_string(file)?)?.row);
    }
    let overlays = inventory::overlay::merge_diagnostics(
        &mut rows,
        Path::new("testdata/parity/inventory/map"),
    )?;
    let mut case_files = Vec::new();
    for root in ["testdata/parity/features", "testdata/parity/plugins"] {
        files(Path::new(root), &mut case_files)?;
    }
    let mut case_ids = BTreeSet::new();
    let mut area_cases = BTreeSet::new();
    let mut bad_cases = Vec::new();
    for file in case_files {
        let in_area = areas.iter().any(|a| {
            file.starts_with(Path::new("testdata/parity/features").join(a))
                || file.starts_with(Path::new("testdata/parity/plugins").join(a))
        });
        let text = match fs::read_to_string(&file) {
            Ok(text) => text,
            Err(error) => {
                if in_area {
                    for case in rows.iter().flat_map(|row| &row.scenarios) {
                        if file.file_stem().and_then(|stem| stem.to_str()) == Some(&case.0) {
                            area_cases.insert(case.0.clone());
                        }
                    }
                }
                bad_cases.push((file, String::new(), in_area, error.to_string()));
                continue;
            }
        };
        match toml::from_str::<ParityCase>(&text) {
            Ok(case) => {
                if in_area {
                    area_cases.insert(case.id.0.clone());
                }
                case_ids.insert(case.id.0);
            }
            Err(error) => {
                // Retain references to malformed cases when determining area membership.
                if in_area {
                    for case in rows.iter().flat_map(|row| &row.scenarios) {
                        if contains_id(&text, &case.0)
                            || file.file_stem().and_then(|stem| stem.to_str()) == Some(&case.0)
                        {
                            area_cases.insert(case.0.clone());
                        }
                    }
                }
                bad_cases.push((file, text, in_area, error.to_string()));
            }
        }
    }
    let area_ids: BTreeSet<_> = overlays
        .iter()
        .filter(|f| area(&f.path).is_some_and(|name| areas.contains(&name)))
        .flat_map(|f| f.row_ids.iter().cloned())
        .collect();
    let selected: Vec<_> = rows
        .iter()
        .filter(|r| {
            selected_row(
                r,
                &row_patterns,
                &area_ids,
                &area_cases,
                row_filter.is_some(),
                area_filter.is_some(),
            )
        })
        .cloned()
        .collect();
    let selected_ids: BTreeSet<_> = selected.iter().map(|r| r.id.0.as_str()).collect();
    let mut errors = Vec::new();
    if filtered && selected.is_empty() {
        errors.push(format!(
            "no rows selected by {}",
            match (row_filter, area_filter) {
                (Some(rows), Some(area)) => format!("--rows {rows} and --area {area}"),
                (Some(rows), None) => format!("--rows {rows}"),
                (None, Some(area)) => format!("--area {area}"),
                (None, None) => unreachable!(),
            }
        ));
    }
    for (file, text, in_area, error) in bad_cases {
        let related = !filtered
            || (area_filter.is_some() && row_filter.is_none() && in_area)
            || selected.iter().flat_map(|row| &row.scenarios).any(|case| {
                contains_id(&text, &case.0)
                    || file.file_stem().and_then(|stem| stem.to_str()) == Some(&case.0)
            });
        let message = format!("{}: invalid scenario: {error}", file.display());
        if related {
            errors.push(message);
        } else {
            eprintln!("warning: {message}");
        }
    }
    for file in overlays {
        let related = !filtered
            || (area_filter.is_some()
                && row_filter.is_none()
                && area(&file.path).is_some_and(|a| areas.contains(&a)))
            || file.row_ids.iter().any(|id| {
                selected_ids.contains(id.as_str())
                    || (row_filter.is_some()
                        && area_filter.is_none()
                        && matches_any(&row_patterns, id))
            });
        for error in file.errors {
            let relevant = if let Some(id) = &error.row_id {
                mapping_selected(
                    id,
                    &row_patterns,
                    &area_ids,
                    &selected_ids,
                    row_filter.is_some(),
                    area_filter.is_some(),
                )
            } else {
                related
            };
            if relevant {
                errors.push(error.message);
            } else {
                eprintln!("warning: {}", error.message);
            }
        }
    }
    let base = baseline()?;
    let all_differences = difference_files(
        Path::new("testdata/parity/differences.toml"),
        Path::new("testdata/parity/differences"),
        &selected,
        filtered,
        &areas,
        row_filter.is_some(),
        &mut errors,
    )?;
    let differences = all_differences;
    let all_required = required(path, vemna_root)?;
    let required: BTreeSet<_> = if filtered {
        all_required
            .iter()
            .filter(|id| {
                (area_filter.is_none() && row_filter.is_some() && matches_any(&row_patterns, id))
                    || selected.iter().any(|r| {
                        r.id.0 == **id
                            || r.upstream.audit_id.as_ref() == Some(*id)
                            || r.noko.manifest_ref.as_ref() == Some(*id)
                            || r.noko
                                .surface_op_id
                                .as_ref()
                                .is_some_and(|op| format!("surface:{op}") == **id)
                    })
            })
            .cloned()
            .collect()
    } else {
        all_required.clone()
    };
    let known = inventory::known_ids(Path::new("."))?;
    let observed = observed(&base, vemna_root);
    let matrix = run
        .map(|r| {
            fs::read(Path::new(r).join("matrix.json"))
                .map_err(Box::<dyn Error>::from)
                .and_then(|b| {
                    serde_json::from_slice::<MatrixReport>(&b).map_err(Box::<dyn Error>::from)
                })
        })
        .transpose()?;
    errors.extend(coverage::check(&CoverageInput {
        required: &required,
        known: &known,
        rows: &selected,
        differences: &differences,
        baseline: &base,
        observed: &observed,
        run: matrix.as_ref().zip(run.map(Path::new)),
    }));
    for row in &selected {
        for case in &row.scenarios {
            if !case_ids.contains(&case.0) {
                errors.push(format!(
                    "row {} references missing scenario {}",
                    row.id.0, case.0
                ));
            }
        }
    }
    println!(
        "coverage totals: {} rows, {} selected; {} required IDs",
        rows.len(),
        selected.len(),
        all_required.len()
    );
    errors.sort();
    errors.dedup();
    if errors.is_empty() {
        println!(
            "coverage passed; proposed differences: {}",
            differences
                .iter()
                .filter(|d| d.decision_ref.starts_with("PROPOSED:"))
                .count()
        );
        Ok(())
    } else {
        Err(invalid(errors.join("\n")))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn difference_ids_match_complete_tokens() {
        assert!(contains_id("id = 'DIFF-A'", "DIFF-A"));
        assert!(!contains_id("id = 'DIFF-AB'", "DIFF-A"));
    }
    #[test]
    fn area_and_comma_globs_intersect() {
        let mut rows = inventory::draft([
            "surface:alpha".to_owned(),
            "surface:beta".to_owned(),
            "surface:gamma".to_owned(),
        ]);
        rows[1]
            .scenarios
            .push(noko_parity::CaseId("case-beta".into()));
        let area_ids = BTreeSet::from(["surface:alpha".into()]);
        let area_cases = BTreeSet::from(["case-beta".into()]);
        let globs = patterns(Some("*alpha,*beta")).unwrap();
        assert!(selected_row(
            &rows[0],
            &globs,
            &area_ids,
            &area_cases,
            true,
            true
        ));
        assert!(selected_row(
            &rows[1],
            &globs,
            &area_ids,
            &area_cases,
            true,
            true
        ));
        assert!(!selected_row(
            &rows[2],
            &globs,
            &area_ids,
            &area_cases,
            true,
            true
        ));
        assert!(patterns(Some("a,,b")).is_err());
    }
    #[test]
    fn broken_difference_file_does_not_prevent_other_files_loading() {
        let home = noko_parity::sandbox::IsolatedHome::new(false).unwrap();
        let dir = home.path("project/diffs");
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("bad.toml"), "[[difference]]\nid='DIFF-BAD'\n").unwrap();
        fs::write(dir.join("good.toml"), "[[difference]]\nid='DIFF-GOOD'\ncase_ids=['case']\nclass='d25-superseded'\ndecision_ref='doc'\norigin='test'\nreason='test'\ntest='case'\n[difference.expected_noko]\nexit=0\nerror_class='none'\nstdout_contract='literal:'\n").unwrap();
        let mut errors = vec![];
        let data = difference_files(
            &dir.join("missing.toml"),
            &dir,
            &[],
            false,
            &[],
            false,
            &mut errors,
        )
        .unwrap();
        assert_eq!(data.len(), 1);
        assert!(errors[0].contains("bad.toml"));
        errors.clear();
        let data = difference_files(
            &dir.join("missing.toml"),
            &dir,
            &[],
            true,
            &["other"],
            false,
            &mut errors,
        )
        .unwrap();
        assert!(data.is_empty());
        assert!(errors.is_empty());
    }
    #[test]
    fn filtered_overlay_differences_include_selected_scenarios() {
        let home = noko_parity::sandbox::IsolatedHome::new(false).unwrap();
        let dir = home.path("project/diffs");
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("overlay.toml"), "[[difference]]\nid='DIFF-A'\ncase_ids=['case']\nclass='d25-superseded'\ndecision_ref='PROPOSED: review'\norigin='test'\nreason='test'\ntest='case'\n[difference.expected_noko]\nexit=0\nerror_class='none'\nstdout_contract='literal:'\n").unwrap();
        let mut rows = inventory::draft(["surface:example".to_owned()]);
        rows[0].scenarios.push(noko_parity::CaseId("case".into()));
        let mut errors = vec![];
        let differences = difference_files(
            &dir.join("absent.toml"),
            &dir,
            &rows,
            true,
            &["example"],
            false,
            &mut errors,
        )
        .unwrap();
        assert!(errors.is_empty());
        assert_eq!(differences.len(), 1);
        assert!(differences[0].decision_ref.starts_with("PROPOSED:"));
        rows[0].scenarios.clear();
        assert!(
            difference_files(
                &dir.join("absent.toml"),
                &dir,
                &rows,
                true,
                &["example"],
                false,
                &mut errors
            )
            .unwrap()
            .is_empty()
        );
    }
    #[test]
    fn individual_bad_mappings_follow_the_selected_row() {
        let areas = BTreeSet::from(["selected".to_owned(), "unrelated".to_owned()]);
        let selected = BTreeSet::from(["selected"]);
        assert!(mapping_selected(
            "selected",
            &["selected"],
            &areas,
            &selected,
            true,
            true
        ));
        assert!(!mapping_selected(
            "unrelated",
            &["selected"],
            &areas,
            &selected,
            true,
            true
        ));
    }
    #[test]
    fn duplicate_difference_reports_both_paths() {
        let home = noko_parity::sandbox::IsolatedHome::new(false).unwrap();
        let dir = home.path("project/diffs");
        fs::create_dir_all(&dir).unwrap();
        let text = "[[difference]]\nid='DIFF-A'\ncase_ids=['case']\nclass='d25-superseded'\ndecision_ref='doc'\norigin='test'\nreason='test'\ntest='case'\n[difference.expected_noko]\nexit=0\nerror_class='none'\nstdout_contract='literal:'\n";
        fs::write(dir.join("a.toml"), text).unwrap();
        fs::write(dir.join("b.toml"), text).unwrap();
        let mut errors = vec![];
        let result = difference_files(
            &dir.join("absent.toml"),
            &dir,
            &[],
            false,
            &[],
            false,
            &mut errors,
        )
        .unwrap();
        assert_eq!(result.len(), 1);
        assert!(errors[0].contains("a.toml") && errors[0].contains("b.toml"));
    }
}
