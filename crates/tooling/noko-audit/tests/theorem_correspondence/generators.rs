use noko_audit::{test_support::*, *};

pub const IDS: [&str; 3] = ["a", "b", "c"];

pub fn rows() -> Vec<TraceRow> {
    let mut result = Vec::new();
    for id in IDS {
        for disposition in [
            Disposition::Ported,
            Disposition::Replaced,
            Disposition::Remediated,
            Disposition::Excluded,
        ] {
            for reason in [
                None,
                Some(ExclusionReason::Kaiba),
                Some(ExclusionReason::SupersededD25),
            ] {
                for bits in 0..8 {
                    result.push(trace_row_for_tests(
                        id,
                        disposition,
                        reason,
                        if bits & 1 != 0 {
                            vec!["target".into()]
                        } else {
                            vec![]
                        },
                        if bits & 2 != 0 {
                            Some("plan".into())
                        } else {
                            None
                        },
                        if bits & 4 != 0 {
                            vec!["test".into()]
                        } else {
                            vec![]
                        },
                    ));
                }
            }
        }
    }
    assert_eq!(result.len(), 288);
    result
}

pub fn defects() -> Vec<DefectRow> {
    let mut result = Vec::new();
    // An empty ID and the three non-empty IDs exercise all four string fields.
    for id in ["", "a", "b", "c"] {
        for bits in 0..8 {
            for status in [DefectStatus::Remediated, DefectStatus::WaivedByOwner] {
                let mut d = defect_row_for_tests(
                    id,
                    if bits & 1 != 0 { "upstream" } else { "" },
                    if bits & 2 != 0 { "remediation" } else { "" },
                    if bits & 4 != 0 { "verifier" } else { "" },
                );
                d.status = status;
                result.push(d);
            }
        }
    }
    assert_eq!(result.len(), 64);
    result
}

pub fn gaps() -> Vec<GapRow> {
    let mut result = Vec::new();
    for severity in [GapSeverity::Blocker, GapSeverity::Major, GapSeverity::Minor] {
        for status in [GapStatus::Open, GapStatus::Fixed, GapStatus::Accepted] {
            result.push(gap_row_for_tests("a", severity, status));
        }
    }
    assert_eq!(result.len(), 9);
    result
}

pub fn drifts() -> Vec<DriftRow> {
    [
        DriftStatus::Pending,
        DriftStatus::Adopted,
        DriftStatus::Ignored,
    ]
    .into_iter()
    .map(|s| drift_row_for_tests("a", s))
    .collect()
}

// Enumerates ordered lists deterministically without retaining the full Cartesian product.
pub fn lists<T: Clone>(items: &[T], max: usize, mut visit: impl FnMut(&[T])) -> usize {
    fn recurse<T: Clone>(
        items: &[T],
        remaining: usize,
        list: &mut Vec<T>,
        visit: &mut impl FnMut(&[T]),
        count: &mut usize,
    ) {
        visit(list);
        *count += 1;
        if remaining > 0 {
            for item in items {
                list.push(item.clone());
                recurse(items, remaining - 1, list, visit, count);
                list.pop();
            }
        }
    }
    let mut count = 0;
    recurse(items, max, &mut Vec::new(), &mut visit, &mut count);
    count
}

pub fn id_lists() -> Vec<Vec<String>> {
    let ids: Vec<_> = IDS.into_iter().map(str::to_owned).collect();
    let mut result = Vec::new();
    assert_eq!(lists(&ids, 3, |list| result.push(list.to_vec())), 40);
    result
}

pub fn snapshot(
    rows: &[TraceRow],
    required_ids: &[String],
    defects: &[DefectRow],
    required_defect_ids: &[String],
    gaps: &[GapRow],
    drifts: &[DriftRow],
    gates: [bool; 3],
) -> AuditSnapshot {
    snapshot_for_tests(SnapshotForTests {
        rows: rows.to_vec(),
        required_ids: required_ids.to_vec(),
        defects: defects.to_vec(),
        required_defect_ids: required_defect_ids.to_vec(),
        gaps: gaps.to_vec(),
        drifts: drifts.to_vec(),
        formal_clean: gates[0],
        archtest_clean: gates[1],
        supply_chain_clean: gates[2],
    })
}
