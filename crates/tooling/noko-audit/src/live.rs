//! Validation of owner-provided live test evidence.
use serde::{Deserialize, Serialize};
use std::{collections::HashSet, fs, path::Path};

/// A live evidence ledger.
#[derive(Debug, Deserialize)]
pub struct LiveLedger {
    /// Cases in the ledger.
    pub case: Vec<LiveCase>,
}

/// One owner-operated live case and its optional result.
#[derive(Clone, Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct LiveCase {
    pub id: String,
    pub description: String,
    pub commands: Vec<Vec<String>>,
    pub kinko_secrets: Vec<String>,
    pub gates: Vec<String>,
    pub status: String,
    pub date: Option<String>,
    pub revision: Option<String>,
    pub command: Option<String>,
    pub observed: Option<String>,
    pub result: Option<String>,
    pub waiver_ref: Option<String>,
    pub evidence_path: Option<String>,
}

/// Explicit filesystem and decision inputs to the validator.
pub struct LiveDecisions<'a> {
    pub text: &'a str,
    pub root: &'a Path,
}

/// Readiness and case-specific reasons.
#[derive(Debug, Serialize)]
pub struct LiveReport {
    pub ready: bool,
    pub errors: Vec<String>,
    pub not_run: Vec<String>,
}

fn nonempty(value: &Option<String>) -> bool {
    value.as_deref().is_some_and(|s| !s.trim().is_empty())
}

fn valid_date(s: &str) -> bool {
    // RFC 3339 numeric date and time, with optional fractional seconds and zone.
    let b = s.as_bytes();
    if b.len() < 20
        || b.get(4) != Some(&b'-')
        || b.get(7) != Some(&b'-')
        || !matches!(b.get(10), Some(b'T' | b't'))
        || b.get(13) != Some(&b':')
        || b.get(16) != Some(&b':')
    {
        return false;
    }
    let number = |range: std::ops::Range<usize>| s.get(range)?.parse::<u32>().ok();
    let (Some(y), Some(m), Some(d), Some(h), Some(min), Some(sec)) = (
        number(0..4),
        number(5..7),
        number(8..10),
        number(11..13),
        number(14..16),
        number(17..19),
    ) else {
        return false;
    };
    let leap = y % 4 == 0 && (y % 100 != 0 || y % 400 == 0);
    let days = match m {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 if leap => 29,
        2 => 28,
        _ => 0,
    };
    if d == 0 || d > days || h > 23 || min > 59 || sec > 60 {
        return false;
    }
    let mut rest = &s[19..];
    if rest.starts_with('.') {
        rest = &rest[1..];
        let digits = rest.bytes().take_while(u8::is_ascii_digit).count();
        if digits == 0 {
            return false;
        }
        rest = &rest[digits..];
    }
    if rest.eq_ignore_ascii_case("z") {
        return true;
    }
    let zone = rest.as_bytes();
    zone.len() == 6
        && matches!(zone[0], b'+' | b'-')
        && zone[3] == b':'
        && rest
            .get(1..3)
            .and_then(|v| v.parse::<u8>().ok())
            .is_some_and(|v| v <= 23)
        && rest
            .get(4..6)
            .and_then(|v| v.parse::<u8>().ok())
            .is_some_and(|v| v <= 59)
}

fn decision_exists(reference: &str, text: &str) -> bool {
    let Some(digits) = reference.strip_prefix('D') else {
        return false;
    };
    if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return false;
    }
    text.lines().any(|line| {
        let line = line.trim_start();
        let entry = if line.starts_with('|') {
            line.trim_start_matches('|').trim_start()
        } else if line.starts_with('#') {
            line.trim_start_matches('#').trim_start()
        } else if let Some(entry) = line.strip_prefix("- ") {
            entry
        } else {
            return false;
        };
        entry.strip_prefix(reference).is_some_and(|rest| {
            rest.starts_with(|c: char| c == ':' || c == '|' || c.is_whitespace())
        })
    })
}

fn test_summary(log: &str) -> bool {
    let mut passed = false;
    for line in log.lines() {
        let line = line.trim();
        if line.starts_with("SKIP ")
            || (line.starts_with("test ") && line.ends_with(" ... ignored"))
        {
            return false;
        }
        let summary = line.starts_with("test result:") || line.starts_with("Summary [");
        if !summary {
            continue;
        }
        let words: Vec<_> = line
            .split(|c: char| c.is_whitespace() || c == ';' || c == ',')
            .filter(|s| !s.is_empty())
            .collect();
        for pair in words.windows(2) {
            if let Ok(count) = pair[0].parse::<u64>() {
                match pair[1] {
                    "passed" if count > 0 => passed = true,
                    "failed" | "skipped" | "ignored" if count > 0 => return false,
                    _ => {}
                }
            }
        }
    }
    passed
}

fn evidence_ok(case: &LiveCase, root: &Path) -> bool {
    let Some(path) = case
        .evidence_path
        .as_deref()
        .filter(|s| !s.trim().is_empty())
    else {
        return false;
    };
    let Ok(root) = root.canonicalize() else {
        return false;
    };
    let Ok(path) = root.join(path).canonicalize() else {
        return false;
    };
    if !path.starts_with(root) {
        return false;
    }
    let Ok(log) = fs::read_to_string(path) else {
        return false;
    };
    log.ends_with('\n') && log.lines().last() == Some("EXIT_STATUS=0") && test_summary(&log)
}

/// Evaluate the complete V1–V10 ledger without consulting process environment.
#[must_use]
pub fn validate_live(cases: &[LiveCase], decisions: &LiveDecisions<'_>) -> LiveReport {
    let mut report = LiveReport {
        ready: false,
        errors: Vec::new(),
        not_run: Vec::new(),
    };
    let mut ids = HashSet::new();
    for case in cases {
        if !(1..=10).any(|n| case.id == format!("V{n}")) || !ids.insert(case.id.as_str()) {
            report
                .errors
                .push(format!("{}: unknown or duplicate case", case.id));
        }
        if case
            .result
            .as_deref()
            .is_some_and(|result| case.status != "not-run" && case.status != result)
        {
            report
                .errors
                .push(format!("{}: inconsistent status and result", case.id));
        }
        let result = case.result.as_deref().unwrap_or(&case.status);
        match result {
            "pass" => {
                let valid = case.date.as_deref().is_some_and(valid_date)
                    && case
                        .revision
                        .as_deref()
                        .is_some_and(|s| s.len() == 40 && s.bytes().all(|b| b.is_ascii_hexdigit()))
                    && nonempty(&case.command)
                    && nonempty(&case.observed)
                    && evidence_ok(case, decisions.root);
                if !valid {
                    report
                        .errors
                        .push(format!("{}: invalid pass evidence", case.id));
                }
            }
            "waived" => {
                if !case
                    .waiver_ref
                    .as_deref()
                    .is_some_and(|s| decision_exists(s, decisions.text))
                {
                    report.errors.push(format!("{}: invalid waiver", case.id));
                }
            }
            "not-run" => report.not_run.push(case.id.clone()),
            "fail" => report.errors.push(format!("{}: failed", case.id)),
            _ => report.errors.push(format!("{}: invalid result", case.id)),
        }
    }
    for n in 1..=10 {
        let id = format!("V{n}");
        if !ids.contains(id.as_str()) {
            report.errors.push(format!("{id}: missing case"));
        }
    }
    report.ready = report.errors.is_empty() && report.not_run.is_empty();
    report
}
