//! Projection-based parity comparison and evidence provenance checks.
use std::collections::BTreeMap;
use std::path::Path;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::normalize::{NormalizationContext, normalize_pair};
use crate::{
    CaseEvidence, Difference, DifferenceClass, EvidenceComparator, ParityCase, ParityError,
    ParityVerdict,
};

/// A recorded upstream observation bound to the baseline used to capture it.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RecordedEvidence {
    pub baseline_digest: String,
    pub evidence: CaseEvidence,
}

/// Read a recorded observation; stale or missing provenance is not usable evidence.
pub fn read_recorded(path: &Path, baseline_digest: &str) -> Result<CaseEvidence, String> {
    if baseline_digest.is_empty() {
        return Err("baseline digest is missing".into());
    }
    let bytes = std::fs::read(path).map_err(|e| format!("cannot read recorded evidence: {e}"))?;
    let recorded: RecordedEvidence =
        serde_json::from_slice(&bytes).map_err(|e| format!("invalid recorded evidence: {e}"))?;
    if recorded.baseline_digest != baseline_digest {
        return Err("recorded evidence has a stale baseline digest".into());
    }
    Ok(recorded.evidence)
}

/// Load a JSON contract or schema from an expected file.
pub fn read_expected(path: &Path) -> Result<Value, String> {
    let bytes = std::fs::read(path).map_err(|e| format!("cannot read expected file: {e}"))?;
    serde_json::from_slice(&bytes).map_err(|e| format!("invalid expected JSON: {e}"))
}

/// Inputs that cannot be inferred from the evidence model itself.
pub struct Comparator {
    /// The caller has established that network isolation was available.
    pub netguard_available: bool,
    /// Expected executable digests from the active baseline.
    pub riela_sha256: String,
    pub noko_sha256: String,
    /// Normalization configuration, including per-product roots and terminology.
    pub normalization: NormalizationContext,
    /// Expected values, schemas or event subsequences, keyed by projection.
    pub expected: BTreeMap<String, Value>,
    /// Reviewed differences available to deferred rules.
    pub differences: Vec<Difference>,
}

fn inconclusive(reason: impl Into<String>) -> ParityVerdict {
    ParityVerdict::Inconclusive {
        reason: reason.into(),
    }
}

fn mismatch(field: &str, riela: &Value, noko: &Value) -> ParityVerdict {
    ParityVerdict::Mismatch {
        field: field.into(),
        riela: riela.clone(),
        noko: noko.clone(),
    }
}

fn projection<'a>(value: &'a Value, path: &str) -> Option<&'a Value> {
    if path.is_empty() || path == "$" {
        return Some(value);
    }
    value.pointer(path)
}

fn exit_class(value: &Value) -> Option<&str> {
    if let Some(class) = value.as_str() {
        return Some(class);
    }
    match value.as_i64()? {
        0 => Some("success"),
        2 => Some("usage"),
        _ => Some("failure"),
    }
}

fn expected_exit_matches(expected: &crate::ExpectedNoko, step: &Value) -> Option<bool> {
    match (expected.exit, expected.exit_class.as_deref()) {
        (Some(code), None) if code >= 0 => Some(step.get("exit")?.as_i64()? == i64::from(code)),
        (None, Some(class @ ("success" | "usage" | "failure" | "signaled"))) => {
            Some(step.get("exit_class")?.as_str()? == class)
        }
        _ => None,
    }
}

// A step-scoped ledger entry can explain an exit mismatch only when its
// executable Noko contract holds. Continue evaluating all remaining rules.
fn exit_difference<'a>(
    case: &ParityCase,
    differences: &'a [Difference],
    path: &str,
    evidence: &Value,
    reference: &Value,
) -> Option<&'a Difference> {
    let index = path
        .strip_prefix("/steps/")?
        .strip_suffix("/exit")?
        .parse::<usize>()
        .ok()?;
    let crate::Step::Configured { options, .. } = case.steps.get(index)? else {
        return None;
    };
    let id = options.difference.as_deref()?;
    let difference = differences
        .iter()
        .find(|d| d.id.0 == id && d.case_ids.contains(&case.id))?;
    if difference.expected_reference == Some(crate::ExpectedReference::Timeout)
        && reference
            .pointer(&format!("/steps/{index}/exit_class"))?
            .as_str()?
            != "timeout"
    {
        return None;
    }
    let step = evidence.pointer(&format!("/steps/{index}"))?;
    let expected = &difference.expected_noko;
    if expected_exit_matches(expected, step) != Some(true) {
        return None;
    }
    let stderr = step.get("stderr")?.as_str()?;
    let error_matches = if expected.error_class == "none" {
        stderr.is_empty()
    } else if let Some(text) = expected.error_class.strip_prefix("stderr-contains:") {
        !text.is_empty() && stderr.contains(text)
    } else {
        serde_json::from_str::<Value>(stderr)
            .ok()?
            .get("error_class")?
            .as_str()?
            == expected.error_class
    };
    let stdout = step.get("stdout")?.as_str()?;
    let stdout_matches = if let Some(text) = expected.stdout_contract.strip_prefix("literal:") {
        stdout == text
    } else if let Some(text) = expected.stdout_contract.strip_prefix("contains:") {
        !text.is_empty() && stdout.contains(text)
    } else {
        false
    };
    (error_matches && stdout_matches).then_some(difference)
}

fn same_shape(a: &Value, b: &Value) -> bool {
    match (a, b) {
        (Value::Null, Value::Null)
        | (Value::Bool(_), Value::Bool(_))
        | (Value::Number(_), Value::Number(_))
        | (Value::String(_), Value::String(_)) => true,
        (Value::Array(a), Value::Array(b)) => {
            a.len() == b.len() && a.iter().zip(b).all(|(a, b)| same_shape(a, b))
        }
        (Value::Object(a), Value::Object(b)) => {
            a.len() == b.len()
                && a.iter()
                    .all(|(k, v)| b.get(k).is_some_and(|w| same_shape(v, w)))
        }
        _ => false,
    }
}

// Validate every branch before evaluating so unsupported schema keywords cannot
// be hidden by an absent property or a different JSON value type.
fn supported_schema(schema: &Value) -> bool {
    let Some(object) = schema.as_object() else {
        return false;
    };
    object.iter().all(|(key, value)| match key.as_str() {
        "$schema" => value.is_string(),
        "type" => value.as_str().is_some_and(|s| {
            matches!(
                s,
                "null" | "boolean" | "number" | "integer" | "string" | "array" | "object"
            )
        }),
        "properties" => value
            .as_object()
            .is_some_and(|map| map.values().all(supported_schema)),
        "required" => value
            .as_array()
            .is_some_and(|a| a.iter().all(Value::is_string)),
        "items" => supported_schema(value),
        "additionalProperties" => value.is_boolean(),
        "enum" => value.as_array().is_some_and(|a| !a.is_empty()),
        "const" => true,
        _ => false,
    })
}

// A deliberately small, fail-closed JSON Schema subset for contract fixtures.
fn schema_matches(schema: &Value, value: &Value) -> Option<bool> {
    let object = schema.as_object()?;
    if object.keys().any(|key| {
        !matches!(
            key.as_str(),
            "$schema"
                | "type"
                | "properties"
                | "required"
                | "items"
                | "additionalProperties"
                | "enum"
                | "const"
        )
    }) {
        return None;
    }
    if let Some(kind) = object.get("type") {
        let valid = match kind.as_str()? {
            "null" => value.is_null(),
            "boolean" => value.is_boolean(),
            "number" => value.is_number(),
            "integer" => value.as_i64().is_some() || value.as_u64().is_some(),
            "string" => value.is_string(),
            "array" => value.is_array(),
            "object" => value.is_object(),
            _ => return None,
        };
        if !valid {
            return Some(false);
        }
    }
    if let Some(allowed) = object.get("enum")
        && !allowed.as_array()?.contains(value)
    {
        return Some(false);
    }
    if let Some(expected) = object.get("const")
        && expected != value
    {
        return Some(false);
    }
    if let Some(map) = value.as_object() {
        if let Some(required) = object.get("required") {
            for key in required.as_array()? {
                if !map.contains_key(key.as_str()?) {
                    return Some(false);
                }
            }
        }
        let properties = match object.get("properties") {
            Some(value) => Some(value.as_object()?),
            None => None,
        };
        if let Some(properties) = properties {
            for (key, subschema) in properties {
                if let Some(item) = map.get(key)
                    && !schema_matches(subschema, item)?
                {
                    return Some(false);
                }
            }
        }
        if object.get("additionalProperties").and_then(Value::as_bool) == Some(false)
            && map
                .keys()
                .any(|key| !properties.is_some_and(|props| props.contains_key(key)))
        {
            return Some(false);
        }
    }
    if let Some(items) = object.get("items")
        && let Some(array) = value.as_array()
    {
        for item in array {
            if !schema_matches(items, item)? {
                return Some(false);
            }
        }
    }
    Some(true)
}

fn subsequence(expected: &[Value], actual: &[Value]) -> bool {
    let mut iter = actual.iter();
    expected
        .iter()
        .all(|item| iter.by_ref().any(|candidate| candidate == item))
}

fn side_effects(value: &Value) -> Option<Value> {
    let (trace, mut writes) = if let Some(trace) = value.as_array() {
        (trace, Vec::new())
    } else {
        let object = value.as_object()?;
        (
            object.get("mock_trace")?.as_array()?,
            object.get("fs_snapshot")?.as_object()?.keys().collect(),
        )
    };
    writes.sort_unstable();
    let mut requests = Vec::with_capacity(trace.len());
    for request in trace {
        let request = request.as_object()?;
        let kind = request.get("kind").or_else(|| request.get("method"))?;
        let body = request.get("body").or_else(|| request.get("body_digest"))?;
        requests.push(json!({"kind": kind, "body": body}));
    }
    Some(json!({"count": requests.len(), "requests": requests, "fs_snapshot": writes}))
}

fn is_fs_snapshot(step: &crate::Step) -> bool {
    match step {
        crate::Step::FsSnapshot { .. } => true,
        crate::Step::Configured { step, .. } => is_fs_snapshot(step),
        _ => false,
    }
}

// Compare the explicitly selected filesystem snapshots in the ordered sequence.
fn fs_changes(
    case: &ParityCase,
    value: &Value,
    before_index: usize,
    after_index: usize,
) -> Option<Value> {
    let steps = value.get("steps")?.as_array()?;
    if before_index >= after_index
        || !is_fs_snapshot(case.steps.get(before_index)?)
        || !is_fs_snapshot(case.steps.get(after_index)?)
    {
        return None;
    }
    let before = steps.get(before_index)?.get("fs_snapshot")?.as_object()?;
    let after = steps.get(after_index)?.get("fs_snapshot")?.as_object()?;
    let mut changed: Vec<_> = before
        .keys()
        .chain(after.keys())
        .filter(|key| before.get(*key) != after.get(*key))
        .cloned()
        .collect();
    changed.sort();
    changed.dedup();
    Some(json!(changed))
}

fn unknown_command(step: &Value) -> bool {
    let Some(stderr) = step.get("stderr").and_then(Value::as_str) else {
        return false;
    };
    let class = serde_json::from_str::<Value>(stderr).ok().and_then(|v| {
        v.get("error_class")
            .and_then(Value::as_str)
            .map(str::to_owned)
    });
    class.as_deref() == Some("unknown-command")
        || stderr.trim().eq_ignore_ascii_case("unknown command")
}

fn first_step(value: &Value) -> Option<&Value> {
    if value.get("exit").is_some() {
        Some(value)
    } else {
        value.get("steps")?.as_array()?.first()
    }
}

impl Comparator {
    /// Compare a Noko-only case against its explicit upstream-absent contract.
    #[must_use]
    pub fn compare_upstream_absent(&self, case: &ParityCase, noko: &CaseEvidence) -> ParityVerdict {
        if !self.netguard_available
            || noko.case_id != case.id
            || noko.product != "noko"
            || self.noko_sha256.is_empty()
            || noko.binary_sha256 != self.noko_sha256
            || noko.steps.len() != case.steps.len()
            || case.steps.is_empty()
        {
            return inconclusive("Noko evidence or provenance is missing");
        }
        if case.compare.is_empty() || case.compare[0].rule != "upstream-absent" {
            return inconclusive("Noko-only case requires an upstream-absent rule");
        }
        let Some(expected) = &case.expected_noko else {
            return inconclusive("missing expected_noko contract");
        };
        let stdout_contract = &expected.stdout_contract;
        let stdout_matcher = if let Some(expected) = stdout_contract.strip_prefix("literal:") {
            Some((false, expected))
        } else {
            stdout_contract
                .strip_prefix("contains:")
                .filter(|expected| !expected.is_empty())
                .map(|expected| (true, expected))
        };
        let Some((contains, stdout)) = stdout_matcher else {
            return inconclusive("expected_noko stdout contract is invalid");
        };
        let Ok(value) = serde_json::to_value(noko) else {
            return inconclusive("cannot serialize Noko evidence");
        };
        let Some(step) = projection(&value, &case.compare[0].projection).and_then(first_step)
        else {
            return inconclusive("missing Noko command evidence");
        };
        let Some(stderr) = step.get("stderr").and_then(Value::as_str) else {
            return inconclusive("missing Noko stderr");
        };
        let error_matches =
            if let Some(expected_text) = expected.error_class.strip_prefix("stderr-contains:") {
                if expected_text.is_empty() {
                    return inconclusive("expected_noko stderr contract is invalid");
                }
                stderr.contains(expected_text)
            } else {
                let actual_class = serde_json::from_str::<Value>(stderr)
                    .ok()
                    .and_then(|v| {
                        v.get("error_class")
                            .and_then(Value::as_str)
                            .map(str::to_owned)
                    })
                    .unwrap_or_default();
                actual_class == expected.error_class
            };
        let Some(exit_matches) = expected_exit_matches(expected, step) else {
            return inconclusive("expected exit contract or evidence is unavailable");
        };
        let stdout_matches = step
            .get("stdout")
            .and_then(Value::as_str)
            .is_some_and(|actual| {
                if contains {
                    actual.contains(stdout)
                } else {
                    actual == stdout
                }
            });
        if !(exit_matches && stdout_matches && error_matches) {
            return mismatch(&case.compare[0].projection, &json!(expected), step);
        }
        for rule in &case.compare[1..] {
            if rule.rule != "fs-changes" {
                return inconclusive("unsupported Noko-only comparison rule");
            }
            let (Some(before), Some(after)) = (rule.before_step, rule.after_step) else {
                return inconclusive("fs-changes requires before_step and after_step");
            };
            let Some(actual) = fs_changes(case, &value, before, after) else {
                return inconclusive("missing before/after filesystem snapshots");
            };
            let expected = self
                .expected
                .get(&rule.projection)
                .cloned()
                .unwrap_or_else(|| json!([]));
            if actual != expected {
                return mismatch(&rule.projection, &expected, &actual);
            }
        }
        ParityVerdict::Pass
    }
}

impl Comparator {
    /// Compare and record each rule as it is evaluated.
    pub fn compare_traced(
        &self,
        case: &ParityCase,
        riela: &CaseEvidence,
        noko: &CaseEvidence,
        evaluated: &mut Vec<crate::ComparisonRule>,
    ) -> Result<ParityVerdict, ParityError> {
        if !self.netguard_available {
            return Ok(inconclusive("netguard unavailable"));
        }
        if riela.case_id != case.id
            || noko.case_id != case.id
            || riela.product != "riela"
            || noko.product != "noko"
        {
            return Ok(inconclusive("evidence case or product does not match"));
        }
        if self.riela_sha256.is_empty()
            || self.noko_sha256.is_empty()
            || riela.binary_sha256 != self.riela_sha256
            || noko.binary_sha256 != self.noko_sha256
        {
            return Ok(inconclusive(
                "evidence binary provenance is missing or stale",
            ));
        }
        if riela.steps.len() != case.steps.len()
            || noko.steps.len() != case.steps.len()
            || case.compare.is_empty()
        {
            return Ok(inconclusive("evidence or comparison rules are missing"));
        }
        let raw_r = serde_json::to_value(riela)?;
        let raw_n = serde_json::to_value(noko)?;
        for (index, step) in case.steps.iter().enumerate() {
            let crate::Step::Configured { options, .. } = step else {
                continue;
            };
            let Some(id) = options.difference.as_deref() else {
                continue;
            };
            if self.differences.iter().any(|d| {
                d.id.0 == id
                    && d.case_ids.contains(&case.id)
                    && d.expected_reference == Some(crate::ExpectedReference::Timeout)
            }) {
                let path = format!("/steps/{index}/exit");
                if exit_difference(case, &self.differences, &path, &raw_n, &raw_r).is_none() {
                    return Ok(mismatch(
                        &path,
                        raw_r
                            .pointer(&format!("/steps/{index}"))
                            .unwrap_or(&Value::Null),
                        raw_n
                            .pointer(&format!("/steps/{index}"))
                            .unwrap_or(&Value::Null),
                    ));
                }
            }
        }
        let (mut norm_r, mut norm_n) = (raw_r.clone(), raw_n.clone());
        if let Err(error) = normalize_pair(
            &mut norm_r,
            &mut norm_n,
            &case.normalize,
            &self.normalization,
        ) {
            if let Some(pointer) = error.strip_prefix("non-monotonic timestamp at ")
                && let (Some(r), Some(n)) =
                    (projection(&raw_r, pointer), projection(&raw_n, pointer))
            {
                return Ok(mismatch(pointer, r, n));
            }
            return Ok(inconclusive(format!("normalization failed: {error}")));
        }
        let mut intended = None;
        for rule in &case.compare {
            evaluated.push(rule.clone());
            let (r, n) = if rule.rule == "normalized" {
                (&norm_r, &norm_n)
            } else {
                (&raw_r, &raw_n)
            };
            let riela_projection = rule.projection_riela.as_deref().unwrap_or(&rule.projection);
            let noko_projection = rule.projection_noko.as_deref().unwrap_or(&rule.projection);
            // Noko contracts and filesystem changes do not require a matching
            // Riela field: snapshots are selected by step index, and a contract
            // explicitly asserts only the Noko projection.
            if rule.rule == "fs-changes" {
                let (Some(before), Some(after)) = (rule.before_step, rule.after_step) else {
                    return Ok(inconclusive(
                        "fs-changes requires before_step and after_step",
                    ));
                };
                let Some(actual) = fs_changes(case, n, before, after) else {
                    return Ok(inconclusive("missing Noko filesystem snapshots"));
                };
                if let Some(expected) = self.expected.get(&rule.projection) {
                    if &actual != expected {
                        return Ok(mismatch(&rule.projection, expected, &actual));
                    }
                } else {
                    let Some(upstream) = fs_changes(case, r, before, after) else {
                        return Ok(inconclusive("missing Riela filesystem snapshots"));
                    };
                    if upstream != actual {
                        return Ok(mismatch(&rule.projection, &upstream, &actual));
                    }
                }
                continue;
            }
            if rule.rule == "noko-contract" {
                let Some(actual) = projection(n, noko_projection) else {
                    return Ok(inconclusive(format!(
                        "missing Noko projection {}",
                        noko_projection
                    )));
                };
                let Some(expected) = self.expected.get(&rule.projection) else {
                    return Ok(inconclusive("missing Noko contract"));
                };
                if expected != actual {
                    return Ok(mismatch(&rule.projection, expected, actual));
                }
                continue;
            }
            // A timed-out reference cannot produce later output from that step.
            // Only skip projections belonging to the already-validated step.
            if let Some(id) = &intended
                && let Some(difference) = self.differences.iter().find(|d| &d.id == id && d.expected_reference == Some(crate::ExpectedReference::Timeout))
                && case.steps.iter().enumerate().any(|(index, step)| matches!(step, crate::Step::Configured { options, .. } if options.difference.as_deref() == Some(difference.id.0.as_str())) && riela_projection.starts_with(&format!("/steps/{index}/")))
            {
                continue;
            }
            let Some(rv) = projection(r, riela_projection) else {
                return Ok(inconclusive(format!(
                    "missing Riela projection {}",
                    riela_projection
                )));
            };
            let Some(nv) = projection(n, noko_projection) else {
                return Ok(inconclusive(format!(
                    "missing Noko projection {}",
                    noko_projection
                )));
            };
            let matched = match rule.rule.as_str() {
                "equivalent" | "normalized" => rv == nv,
                "exit-class" => match (exit_class(rv), exit_class(nv)) {
                    (Some(a), Some(b)) => a == b,
                    (None, Some(_))
                        if rv.is_null()
                            && exit_difference(
                                case,
                                &self.differences,
                                noko_projection,
                                &raw_n,
                                &raw_r,
                            )
                            .is_some() =>
                    {
                        false
                    }
                    _ => return Ok(inconclusive("missing exit code")),
                },
                "schema" => match self.expected.get(&rule.projection) {
                    Some(schema) if supported_schema(schema) => match schema_matches(schema, nv) {
                        Some(valid) => valid,
                        None => return Ok(inconclusive("unsupported or invalid schema")),
                    },
                    Some(_) => return Ok(inconclusive("unsupported or invalid schema")),
                    None => same_shape(rv, nv),
                },
                "side-effects" => match (side_effects(rv), side_effects(nv)) {
                    (Some(a), Some(b)) => a == b,
                    _ => return Ok(inconclusive("missing side-effect evidence")),
                },
                "event-order" => {
                    let expected = self.expected.get(&rule.projection).unwrap_or(rv);
                    match (expected.as_array(), nv.as_array()) {
                        (Some(a), Some(b)) => subsequence(a, b),
                        _ => return Ok(inconclusive("missing event sequence")),
                    }
                }
                "absent" => {
                    let (Some(rs), Some(ns)) = (first_step(rv), first_step(nv)) else {
                        return Ok(inconclusive("missing command evidence"));
                    };
                    let Some(rexit) = rs.get("exit").and_then(Value::as_i64) else {
                        return Ok(inconclusive("missing Riela exit"));
                    };
                    let Some(nexit) = ns.get("exit").and_then(Value::as_i64) else {
                        return Ok(inconclusive("missing Noko exit"));
                    };
                    rexit != 2 && nexit == 2 && unknown_command(ns)
                }
                "deferred" => {
                    let Some(difference) = self.differences.iter().find(|d| {
                        d.class == DifferenceClass::Impl11Deferred && d.case_ids.contains(&case.id)
                    }) else {
                        return Ok(inconclusive("missing impl11-deferred difference"));
                    };
                    let expected = &difference.expected_noko;
                    if expected.error_class.starts_with("unverified")
                        || expected.stdout_contract.is_empty()
                    {
                        return Ok(inconclusive("deferred contract is unverified"));
                    }
                    // Ledger descriptions are not executable assertions. Only explicit
                    // literal contracts have unambiguous byte-for-byte semantics.
                    let Some(expected_stdout) = expected.stdout_contract.strip_prefix("literal:")
                    else {
                        return Ok(inconclusive(
                            "deferred stdout contract is descriptive, not executable",
                        ));
                    };
                    let Some(step) = first_step(nv) else {
                        return Ok(inconclusive("missing deferred command evidence"));
                    };
                    let Some(exit_matches) = expected_exit_matches(expected, step) else {
                        return Ok(inconclusive(
                            "deferred exit contract or evidence is unavailable",
                        ));
                    };
                    let Some(stderr) = step.get("stderr").and_then(Value::as_str) else {
                        return Ok(inconclusive("missing Noko stderr"));
                    };
                    let Some(stdout) = step.get("stdout").and_then(Value::as_str) else {
                        return Ok(inconclusive("missing Noko stdout"));
                    };
                    let error_class = serde_json::from_str::<Value>(stderr).ok().and_then(|v| {
                        v.get("error_class")
                            .and_then(Value::as_str)
                            .map(str::to_owned)
                    });
                    if exit_matches
                        && error_class.as_deref() == Some(expected.error_class.as_str())
                        && stdout == expected_stdout
                    {
                        intended = Some(difference.id.clone());
                        true
                    } else {
                        false
                    }
                }
                _ => {
                    return Ok(inconclusive(format!(
                        "unknown comparison rule {}",
                        rule.rule
                    )));
                }
            };
            if !matched {
                if rule.rule == "exit-class"
                    && let Some(difference) =
                        exit_difference(case, &self.differences, noko_projection, &raw_n, &raw_r)
                {
                    intended = Some(difference.id.clone());
                    continue;
                }
                return Ok(mismatch(&rule.projection, rv, nv));
            }
        }
        Ok(intended.map_or(ParityVerdict::Pass, |difference| {
            if self
                .differences
                .iter()
                .any(|d| d.id == difference && d.decision_ref.starts_with("PROPOSED:"))
            {
                ParityVerdict::ProposedDifference { difference }
            } else {
                ParityVerdict::IntendedDifference { difference }
            }
        }))
    }
}

impl EvidenceComparator for Comparator {
    fn compare(
        &self,
        case: &ParityCase,
        riela: &CaseEvidence,
        noko: &CaseEvidence,
    ) -> Result<ParityVerdict, ParityError> {
        self.compare_traced(case, riela, noko, &mut Vec::new())
    }
}

#[cfg(test)]
mod fs_change_tests {
    use super::*;

    #[test]
    fn exit_difference_requires_the_expected_reference_and_noko_contract() {
        let case: ParityCase = serde_json::from_value(json!({
            "id":"case", "products":["noko", "riela"], "netguard":"proxy", "mocks":[],
            "normalize":[], "compare":[], "steps":[
                {"kind":"cli", "args":[], "timeout_ms":100, "difference":"D1"}
            ]
        }))
        .unwrap();
        let diff: Difference = toml::from_str("id='D1'\ncase_ids=['case']\nclass='d15-rust-native'\ndecision_ref='decision'\norigin='test'\nreason='test'\ntest='case'\nexpected_reference='timeout'\n[expected_noko]\nexit=2\nerror_class='usage'\nstdout_contract='literal:'\n").unwrap();
        let noko = json!({"steps":[{"exit":2,"stderr":"{\"error_class\":\"usage\"}","stdout":""}]});
        let reference = json!({"steps":[{"exit_class":"timeout"}]});
        assert!(
            exit_difference(
                &case,
                std::slice::from_ref(&diff),
                "/steps/0/exit",
                &noko,
                &reference
            )
            .is_some()
        );
        let wrong = json!({"steps":[{"exit_class":"success"}]});
        assert!(exit_difference(&case, &[diff], "/steps/0/exit", &noko, &wrong).is_none());
    }

    #[test]
    fn named_snapshot_is_recognized() {
        let step: crate::Step = serde_json::from_value(serde_json::json!({
            "kind":"fs-snapshot", "name":"before", "paths":[], "timeout_ms":100
        }))
        .unwrap();
        assert!(is_fs_snapshot(&step));
    }

    #[test]
    fn identifies_added_removed_and_modified_files_including_empty_snapshots() {
        let case: ParityCase = serde_json::from_value(json!({
            "id":"snapshot-test", "products":[], "netguard":"proxy", "mocks":[],
            "normalize":[], "compare":[], "steps":[
                {"kind":"fs-snapshot", "paths":["*"], "timeout_ms":100},
                {"kind":"fs-snapshot", "paths":["*"], "timeout_ms":100}
            ]
        }))
        .unwrap();
        let evidence = json!({"steps":[{"fs_snapshot":{}},{"fs_snapshot":{"new.txt":"a"}}]});
        assert_eq!(fs_changes(&case, &evidence, 0, 1), Some(json!(["new.txt"])));
        let evidence = json!({"steps":[{"fs_snapshot":{"gone":"a", "changed":"a"}},{"fs_snapshot":{"changed":"b"}}]});
        assert_eq!(
            fs_changes(&case, &evidence, 0, 1),
            Some(json!(["changed", "gone"]))
        );
        assert_eq!(fs_changes(&case, &evidence, 1, 0), None);
        assert_eq!(fs_changes(&case, &evidence, 0, 2), None);
    }
}
