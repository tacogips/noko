use std::collections::HashSet;
use std::fs;
use std::path::PathBuf;

use noko_parity::{Baseline, Difference, DifferenceClass};
use serde::Deserialize;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Differences {
    difference: Vec<Difference>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Terms {
    terms: Vec<Term>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Term {
    id: String,
    field: String,
    riela: String,
    noko: String,
    decision_ref: String,
}

fn ledger(name: &str) -> String {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../testdata/parity")
        .join(name);
    fs::read_to_string(&path).unwrap_or_else(|error| panic!("{}: {error}", path.display()))
}

fn assert_id(id: &str, prefix: &str) {
    let suffix = id.strip_prefix(prefix).unwrap_or("");
    assert!(
        suffix.len() == 4 && suffix.bytes().all(|b| b.is_ascii_digit()),
        "invalid ID: {id}"
    );
}

/// The only two files that record decisions. `target/` copies are not accepted.
const DECISION_FILES: [&str; 2] = [
    "impl-plans/records/p7-decisions.md",
    "design-docs/specs/decisions.md",
];

fn repository_file(path: &str) -> String {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../..")
        .join(path);
    fs::read_to_string(&path).unwrap_or_else(|error| panic!("{}: {error}", path.display()))
}

/// GitHub-style heading anchor.
fn slug(heading: &str) -> String {
    heading
        .to_lowercase()
        .chars()
        .filter(|c| c.is_alphanumeric() || matches!(c, ' ' | '-' | '_'))
        .map(|c| if c == ' ' { '-' } else { c })
        .collect()
}

/// Identifiers of decision headings, list entries and decision-table rows.
fn decision_identifiers(text: &str) -> HashSet<String> {
    let mut ids = HashSet::new();
    for line in text.lines() {
        let heading = line.starts_with('#').then(|| line.trim_start_matches('#'));
        let entry = heading
            .or_else(|| line.strip_prefix("- "))
            .or_else(|| line.strip_prefix("| "));
        let Some(entry) = entry.map(str::trim) else {
            continue;
        };
        if heading.is_some() {
            ids.insert(slug(entry));
        }
        let mut words = entry.split([' ', ':', '|', '(', ';', ',']);
        let id = words.next().unwrap_or("");
        let decision = id.strip_prefix('D').is_some_and(|rest| {
            rest.starts_with('-') || rest.starts_with(|c: char| c.is_ascii_digit())
        });
        if !decision {
            continue;
        }
        ids.insert(id.to_owned());
        // "D-P11-RATIFY final" is cited as "D-P11-RATIFY-final".
        if words.next() == Some("final") {
            ids.insert(format!("{id}-final"));
        }
    }
    ids
}

/// A reference passes when its identifier is a decision heading or entry:
/// `ID`, `ID/ID`, `ID #item` or `<decision file>#<ID or heading anchor>`.
fn resolves(reference: &str) -> bool {
    if let Some((path, anchor)) = reference.split_once('#')
        && !path.ends_with(' ')
    {
        return DECISION_FILES.contains(&path)
            && decision_identifiers(&repository_file(path)).contains(anchor);
    }
    let ids: HashSet<String> = DECISION_FILES
        .iter()
        .flat_map(|path| decision_identifiers(&repository_file(path)))
        .collect();
    let reference = reference.split(" #").next().unwrap_or("");
    reference.split('/').all(|id| ids.contains(id))
}

fn assert_reference(reference: &str) {
    assert!(
        resolves(reference),
        "missing decision reference: {reference}"
    );
}

#[test]
fn decision_reference_rule_rejects_non_decision_targets() {
    assert!(resolves("D25"));
    assert!(resolves("design-docs/specs/decisions.md#D25"));
    assert!(resolves("D-P11-RATIFY-final"));
    assert!(!resolves("D-NO-SUCH-DECISION"));
    assert!(!resolves("PROPOSED: pending"));
    assert!(!resolves("design-docs/specs/design-work-pkg-registry.md"));
    assert!(!resolves(
        "target/IMPL-07/p7-decisions.md#2026-12-02-phase-11-design-p11-design-ratified"
    ));
}

#[test]
fn every_ledger_and_overlay_parses_with_unique_ids_and_decisions() {
    let directory =
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../testdata/parity/differences");
    let mut names = vec!["differences.toml".to_owned()];
    for entry in fs::read_dir(directory).expect("read difference overlays") {
        let name = entry.expect("overlay entry").file_name();
        let name = name.to_str().expect("UTF-8 overlay name");
        if name.ends_with(".toml") {
            names.push(format!("differences/{name}"));
        }
    }
    let mut ids = HashSet::new();
    let mut failures = Vec::new();
    for name in names {
        let ledger: toml::Value =
            toml::from_str(&ledger(&name)).unwrap_or_else(|error| panic!("{name}: {error}"));
        if ledger.get("difference").is_none() {
            continue;
        }
        let rows: Differences = ledger
            .try_into()
            .unwrap_or_else(|error| panic!("{name}: {error}"));
        for row in rows.difference {
            assert!(ids.insert(row.id.0.clone()), "duplicate ID: {}", row.id.0);
            if !resolves(&row.decision_ref) {
                failures.push(format!("{name} {}: {}", row.id.0, row.decision_ref));
            }
        }
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

#[test]
fn ledgers_parse_and_have_unique_ids_and_decisions() {
    let baseline: Baseline =
        toml::from_str(&ledger("baseline.toml")).expect("parse baseline ledger");
    assert_eq!(baseline.riela.version, "0.3.13");
    assert_eq!(
        baseline.riela.source_rev,
        "1ef4e014f076884356fb6bab608ac72bef31b64c"
    );
    assert_eq!(
        baseline.riela.inventory_rev,
        "53f3a229bb03d7950df28ec8749c1f98c2635b47"
    );
    assert_eq!(
        baseline.riela.sha256,
        "ad9472310ac1621e1bda92936e6be8615b9403438acbe721bb0f9e730123faec"
    );
    let differences: Differences =
        toml::from_str(&ledger("differences.toml")).expect("parse differences ledger");
    let terms: Terms = toml::from_str(&ledger("terms.toml")).expect("parse terms ledger");

    let mut ids = HashSet::new();
    let deferred_ids: HashSet<&str> = differences
        .difference
        .iter()
        .filter(|row| row.class == DifferenceClass::Impl11Deferred)
        .map(|row| row.id.0.as_str())
        .collect();
    assert_eq!(
        deferred_ids,
        HashSet::from([
            "DIFF-0032",
            "DIFF-0034",
            "DIFF-0035",
            "DIFF-0036",
            "DIFF-0037",
            "DIFF-0056",
        ]),
        "only extension-wave deferred differences should remain"
    );
    for class in [
        DifferenceClass::D25Superseded,
        DifferenceClass::D15RustNative,
        DifferenceClass::D21Remediation,
        DifferenceClass::Impl11Deferred,
    ] {
        assert!(
            differences.difference.iter().any(|row| row.class == class),
            "missing class: {class:?}"
        );
    }
    assert!(!differences.difference.is_empty(), "no differences");
    for difference in differences.difference {
        if let Some(suffix) = difference.id.0.strip_prefix("DIFF-I11-") {
            assert!(
                !suffix.is_empty()
                    && suffix
                        .bytes()
                        .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit() || b == b'-'),
                "invalid ID: {}",
                difference.id.0
            );
        } else if !matches!(
            difference.id.0.as_str(),
            "openrouter-decisions-upstream-absent" | "opencode-acp-upstream-absent"
        ) {
            assert_id(&difference.id.0, "DIFF-");
        }
        assert!(
            ids.insert(difference.id.0.clone()),
            "duplicate ID: {}",
            difference.id.0
        );
        assert_reference(&difference.decision_ref);
        if difference.class == DifferenceClass::Impl11Deferred {
            if difference.id.0 == "DIFF-0056" {
                assert_eq!(
                    difference.decision_ref,
                    "impl-plans/records/p7-decisions.md#2026-12-02-phase-11-design-p11-design-ratified"
                );
                assert_eq!(
                    difference.origin,
                    "p7-decisions: Phase 11 inventory scope, 2026-12-03"
                );
                assert_eq!(
                    difference.closes_by.as_deref(),
                    Some("Phase 7 extension waves")
                );
                assert_eq!(difference.test.0, "plug-kaiba-extension-deferred");
                assert!(difference.case_ids.contains(&difference.test));
            } else {
                assert_eq!(difference.origin, "p7-decisions (transcribed)");
                assert_eq!(difference.closes_by.as_deref(), Some("IMPL-11"));
                assert!(difference.reason.contains("extension waves"));
            }
        }
        assert!(
            !difference.decision_ref.trim().is_empty(),
            "missing decision_ref: {}",
            difference.id.0
        );
    }
    assert!(!terms.terms.is_empty(), "no terms");
    for term in terms.terms {
        assert_id(&term.id, "TERM-");
        assert!(ids.insert(term.id.clone()), "duplicate ID: {}", term.id);
        assert!(
            !term.decision_ref.trim().is_empty(),
            "missing decision_ref: {}",
            term.id
        );
        assert_reference(&term.decision_ref);
        assert!(!term.field.trim().is_empty(), "missing field: {}", term.id);
        assert!(!term.riela.is_empty(), "missing riela term: {}", term.id);
        assert!(!term.noko.is_empty(), "missing noko term: {}", term.id);
    }
}

/// A step override naming a difference that does not cover the case aborts the
/// whole run, so reject it before any case is executed.
#[test]
fn every_case_step_override_is_covered_by_its_difference() {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../testdata/parity");
    let mut covered = HashSet::new();
    let mut cases = Vec::new();
    let mut pending = vec![root.join("differences.toml"), root.join("differences")];
    pending.extend([root.join("features"), root.join("plugins")]);
    while let Some(path) = pending.pop() {
        if path.is_dir() {
            let entries = fs::read_dir(&path).expect("read ledger directory");
            pending.extend(entries.map(|entry| entry.expect("ledger entry").path()));
            continue;
        }
        if path.extension().is_none_or(|extension| extension != "toml") {
            continue;
        }
        let text = fs::read_to_string(&path).expect("read ledger file");
        let value: toml::Value =
            toml::from_str(&text).unwrap_or_else(|error| panic!("{}: {error}", path.display()));
        if let Some(rows) = value.get("difference").and_then(toml::Value::as_array) {
            for row in rows {
                for case in row["case_ids"].as_array().expect("case_ids") {
                    covered.insert((row["id"].to_string(), case.to_string()));
                }
            }
        } else if value.get("steps").is_some() {
            cases.push(value);
        }
    }
    let mut failures = Vec::new();
    for case in cases {
        for step in case["steps"].as_array().expect("steps") {
            let overrides = ["args_noko", "args_riela", "env_noko", "env_riela"]
                .iter()
                .any(|key| step.get(key).is_some());
            let difference = step.get("difference");
            let valid = match difference {
                Some(id) => covered.contains(&(id.to_string(), case["id"].to_string())),
                None => !overrides,
            };
            if !valid {
                failures.push(format!("{}: {difference:?}", case["id"]));
            }
        }
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}
