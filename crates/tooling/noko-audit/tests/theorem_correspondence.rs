use std::collections::BTreeSet;

mod theorem_correspondence {
    pub mod generators;
}
use theorem_correspondence::generators::*;

use noko_audit::{
    Disposition, DriftStatus, GapSeverity, GapStatus, count_defects_for, count_rows_for,
    cutover_ready, surface_missing, valid_defect_row, valid_trace_row,
};

fn manifest() -> toml::Value {
    include_str!("../../../../testdata/audit/theorems.toml")
        .parse()
        .expect("valid theorem manifest")
}

#[test]
fn theorem_manifest_matches_lean() {
    let lean = include_str!("../../../../formal/NokoSpec/Audit/TraceabilityCompleteness.lean");
    let mut clean = String::new();
    let mut chars = lean.chars().peekable();
    let mut depth = 0usize;
    let mut line_comment = false;
    let mut quoted = false;
    while let Some(c) = chars.next() {
        if line_comment {
            if c == '\n' {
                line_comment = false;
                clean.push(' ');
            }
        } else if depth > 0 {
            if c == '/' && chars.peek() == Some(&'-') {
                chars.next();
                depth += 1;
            } else if c == '-' && chars.peek() == Some(&'/') {
                chars.next();
                depth -= 1;
            }
        } else if quoted {
            if c == '\\' {
                chars.next();
            } else if c == '"' {
                quoted = false;
                clean.push(' ');
            }
        } else if c == '-' && chars.peek() == Some(&'-') {
            chars.next();
            line_comment = true;
            clean.push(' ');
        } else if c == '/' && chars.peek() == Some(&'-') {
            chars.next();
            depth = 1;
            clean.push(' ');
        } else if c == '"' {
            quoted = true;
            clean.push(' ');
        } else if c.is_alphanumeric() || c == '_' || c == '\'' {
            clean.push(c);
        } else {
            clean.push(' ');
        }
    }
    assert_eq!(depth, 0, "unclosed Lean block comment");
    let tokens: Vec<_> = clean.split_whitespace().collect();
    let names: BTreeSet<_> = tokens
        .windows(2)
        .filter_map(|pair| (pair[0] == "theorem").then_some(pair[1]))
        .collect();
    let data = manifest();
    let keys: BTreeSet<_> = data
        .as_table()
        .expect("theorem table")
        .keys()
        .map(String::as_str)
        .collect();
    assert_eq!(names, keys);
}

#[test]
fn theorem_manifest_tests_exist() {
    let source = include_str!("theorem_correspondence.rs");
    for (name, entry) in manifest().as_table().expect("theorem table") {
        let test = entry["test"].as_str().expect("test name");
        assert!(
            source
                .lines()
                .map(str::trim)
                .filter(|line| !line.is_empty())
                .collect::<Vec<_>>()
                .windows(2)
                .any(|pair| pair[0] == "#[test]" && pair[1] == format!("fn {test}() {{")),
            "missing test {test} for {name}"
        );
    }
}

#[test]
fn thm_valid_ported_row_has_targets_plan_and_tests() {
    let cases = rows();
    println!("row shapes: {}", cases.len());
    for row in cases {
        if valid_trace_row(&row) && row.disposition != Disposition::Excluded {
            assert!(
                !row.rust_targets.is_empty()
                    && row.plan_ref.is_some()
                    && !row.test_evidence.is_empty()
            );
        }
    }
}

#[test]
fn thm_valid_excluded_row_requires_reason() {
    let cases = rows();
    println!("row shapes: {}", cases.len());
    for row in cases {
        if valid_trace_row(&row) && row.disposition == Disposition::Excluded {
            assert!(row.exclusion_reason.is_some());
        }
    }
}

#[test]
fn thm_surface_diff_empty_iff_complete() {
    let cases = id_lists();
    println!(
        "surface lists: {}, rename mappings: 27, total: {}",
        cases.len(),
        cases.len().pow(3) * 27
    );
    for upstream in &cases {
        for got in &cases {
            for excluded in &cases {
                for a in ["a", "b", "c"] {
                    for b in ["a", "b", "c"] {
                        for c in ["a", "b", "c"] {
                            let rename = |id: &str| {
                                match id {
                                    "a" => a,
                                    "b" => b,
                                    _ => c,
                                }
                                .to_owned()
                            };
                            assert_eq!(
                                surface_missing(upstream, got, &rename, excluded).is_empty(),
                                upstream
                                    .iter()
                                    .all(|id| excluded.contains(id) || got.contains(&rename(id)))
                            );
                        }
                    }
                }
            }
        }
    }
}

const CLEAN: [bool; 3] = [true; 3];
const ROW_LISTS: usize = 1 + 288 + 288 * 288 + 288 * 288 * 288;
const DEFECT_LISTS: usize = 1 + 64 + 64 * 64 + 64 * 64 * 64;

#[test]
fn thm_cutover_ready_implies_unique_valid_disposition() {
    let shapes = rows();
    let required: Vec<String> = IDS.into_iter().map(str::to_owned).collect();
    let mut ready_cases = 0;
    let count = lists(&shapes, 3, |rs| {
        let snap = snapshot(rs, &required, &[], &[], &[], &[], CLEAN);
        if cutover_ready(&snap) {
            ready_cases += 1;
            for id in &required {
                assert_eq!(count_rows_for(rs, id), 1);
                assert!(rs.iter().any(|r| r.id == *id && valid_trace_row(r)));
            }
        }
    });
    assert_eq!(count, ROW_LISTS, "row list count {ROW_LISTS}");
    assert!(ready_cases > 0, "non-vacuous ready snapshots");
}

#[test]
fn thm_missing_required_id_prevents_cutover() {
    let shapes = rows();
    let required: Vec<String> = IDS.into_iter().map(str::to_owned).collect();
    let mut witnesses = 0;
    let count = lists(&shapes, 3, |rs| {
        if required.iter().any(|id| count_rows_for(rs, id) == 0) {
            witnesses += 1;
            assert!(!cutover_ready(&snapshot(
                rs,
                &required,
                &[],
                &[],
                &[],
                &[],
                CLEAN
            )));
        }
    });
    assert_eq!(count, ROW_LISTS, "row list count {ROW_LISTS}");
    assert!(witnesses > 0);
}

#[test]
fn thm_duplicate_row_id_prevents_cutover() {
    let shapes = rows();
    let mut witnesses = 0;
    let count = lists(&shapes, 3, |rs| {
        if rs.iter().any(|r| count_rows_for(rs, &r.id) != 1) {
            witnesses += 1;
            assert!(!cutover_ready(&snapshot(
                rs,
                &[],
                &[],
                &[],
                &[],
                &[],
                CLEAN
            )));
        }
    });
    assert_eq!(count, ROW_LISTS, "row list count {ROW_LISTS}");
    assert!(witnesses > 0);
}

#[test]
fn thm_missing_required_defect_prevents_cutover() {
    let shapes = defects();
    let required: Vec<String> = IDS.into_iter().map(str::to_owned).collect();
    let mut witnesses = 0;
    let count = lists(&shapes, 3, |ds| {
        if required.iter().any(|id| count_defects_for(ds, id) == 0) {
            witnesses += 1;
            assert!(!cutover_ready(&snapshot(
                &[],
                &[],
                ds,
                &required,
                &[],
                &[],
                CLEAN
            )));
        }
    });
    assert_eq!(count, DEFECT_LISTS, "defect list count {DEFECT_LISTS}");
    assert!(witnesses > 0);
}

#[test]
fn thm_duplicate_defect_id_prevents_cutover() {
    let shapes = defects();
    let mut witnesses = 0;
    let count = lists(&shapes, 3, |ds| {
        if ds.iter().any(|d| count_defects_for(ds, &d.id) != 1) {
            witnesses += 1;
            assert!(!cutover_ready(&snapshot(
                &[],
                &[],
                ds,
                &[],
                &[],
                &[],
                CLEAN
            )));
        }
    });
    assert_eq!(count, DEFECT_LISTS, "defect list count {DEFECT_LISTS}");
    assert!(witnesses > 0);
}

#[test]
fn thm_unresolved_defect_prevents_cutover() {
    let shapes = defects();
    let mut witnesses = 0;
    let count = lists(&shapes, 3, |ds| {
        if ds.iter().any(|d| !valid_defect_row(d)) {
            witnesses += 1;
            assert!(!cutover_ready(&snapshot(
                &[],
                &[],
                ds,
                &[],
                &[],
                &[],
                CLEAN
            )));
        }
    });
    assert_eq!(count, DEFECT_LISTS, "defect list count {DEFECT_LISTS}");
    assert!(witnesses > 0);
}

#[test]
fn thm_open_blocker_prevents_cutover() {
    let mut witnesses = 0;
    let count = lists(&gaps(), 2, |gs| {
        if gs
            .iter()
            .any(|g| g.severity == GapSeverity::Blocker && g.status == GapStatus::Open)
        {
            witnesses += 1;
            assert!(!cutover_ready(&snapshot(
                &[],
                &[],
                &[],
                &[],
                gs,
                &[],
                CLEAN
            )));
        }
    });
    assert_eq!(count, 91, "gap list count 91");
    assert!(witnesses > 0);
}

#[test]
fn thm_pending_drift_prevents_cutover() {
    let mut witnesses = 0;
    let count = lists(&drifts(), 2, |ds| {
        if ds.iter().any(|d| d.status == DriftStatus::Pending) {
            witnesses += 1;
            assert!(!cutover_ready(&snapshot(
                &[],
                &[],
                &[],
                &[],
                &[],
                ds,
                CLEAN
            )));
        }
    });
    assert_eq!(count, 13, "drift list count 13");
    assert!(witnesses > 0);
}

#[test]
fn thm_failed_gate_prevents_cutover() {
    let mut cases = 0;
    for bits in 0..8 {
        let gates = [bits & 1 != 0, bits & 2 != 0, bits & 4 != 0];
        assert_eq!(
            cutover_ready(&snapshot(&[], &[], &[], &[], &[], &[], gates)),
            bits == 7
        );
        cases += 1;
    }
    assert_eq!(cases, 8, "gate combinations 8");
}
