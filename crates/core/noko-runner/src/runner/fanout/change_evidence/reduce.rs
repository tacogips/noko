//! Compare every durable record with the current tree.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::PoisonError;

use serde_json::{Map, Value, json};

use super::failure::diagnostic_fields;
use super::store::{EvidenceStore, FAILURE_PREFIX, RECORD_PREFIX, parse_name};
use super::{
    ARTIFACT_ENTRY_SCAN_LIMIT, ARTIFACT_ROOT_LIMIT, DEFAULT_OBSERVATION_INLINE_LIMIT, FailureCode,
    MAX_OBSERVATION_INLINE_LIMIT, SOURCE_ENTRY_LIMIT, SOURCE_FILE_BYTE_LIMIT, SOURCE_PATH_LIMIT,
    SOURCE_TOTAL_BYTE_LIMIT, SnapshotFailure,
};

/// Largest record accepted back: base64 of the source byte limit plus metadata.
const RECORD_BYTE_LIMIT: u64 = 192_000_000;
const OBSERVATIONS_FILE: &str = "observations.json";

pub(super) fn limits() -> Value {
    json!({
        "sourcePaths": SOURCE_PATH_LIMIT,
        "sourceEntries": SOURCE_ENTRY_LIMIT,
        "sourceFileBytes": SOURCE_FILE_BYTE_LIMIT,
        "sourceTotalBytes": SOURCE_TOTAL_BYTE_LIMIT,
        "artifactRoots": ARTIFACT_ROOT_LIMIT,
        "artifactScanEntries": ARTIFACT_ENTRY_SCAN_LIMIT,
    })
}

/// A capture record read back from disk.
struct Record {
    branch_id: String,
    step_id: String,
    artifact_path: String,
    roots: Vec<String>,
    artifact_roots: Vec<String>,
    files: Map<String, Value>,
    artifacts: Map<String, Value>,
}

impl Record {
    fn parse(bytes: &[u8], artifact_path: String) -> Option<Self> {
        let Value::Object(mut record) = serde_json::from_slice(bytes).ok()? else {
            return None;
        };
        let text = |value: Value| match value {
            Value::String(value) => Some(value),
            _ => None,
        };
        let list = |value: Value| match value {
            Value::Array(values) => values.into_iter().map(text).collect::<Option<Vec<_>>>(),
            _ => None,
        };
        let object = |value: Value| match value {
            Value::Object(value) => Some(value),
            _ => None,
        };
        Some(Self {
            branch_id: text(record.remove("branchId")?)?,
            step_id: text(record.remove("stepId")?)?,
            roots: list(record.remove("roots")?)?,
            artifact_roots: list(record.remove("artifactRoots")?)?,
            files: object(record.remove("files")?)?,
            artifacts: object(record.remove("artifacts")?)?,
            artifact_path,
        })
    }
}

struct Observation {
    branch_id: String,
    selection: &'static str,
    path: String,
    reason: &'static str,
    step_id: String,
    snapshot_path: String,
}

/// Result of re-observing one record.
struct Outcome {
    order: (String, u64, u64),
    artifact_path: String,
    observations: Vec<Observation>,
    failure: Option<Value>,
}

fn kind(entry: Option<&Value>) -> &str {
    entry
        .and_then(|entry| entry.get("kind"))
        .and_then(Value::as_str)
        .unwrap_or("missing")
}

fn field<'a>(entry: Option<&'a Value>, name: &str) -> Option<&'a Value> {
    entry.and_then(|entry| entry.get(name))
}

/// The drift reason between two entries, or `None` when unchanged.
fn drift(old: Option<&Value>, new: Option<&Value>, artifact: bool) -> Option<&'static str> {
    let (old_kind, new_kind) = (kind(old), kind(new));
    if old_kind != new_kind {
        return Some(if old_kind == "missing" {
            "entry-added"
        } else if new_kind == "missing" {
            "entry-removed"
        } else {
            "entry-kind-drift"
        });
    }
    if old == new {
        return None;
    }
    let differs = |name| field(old, name) != field(new, name);
    Some(match (artifact, old_kind == "directory") {
        (false, true) if differs("children") => "directory-membership-drift",
        (true, true) if differs("membershipSha256") || differs("entryCount") => {
            "artifact-membership-drift"
        }
        (true, false) => "artifact-content-drift",
        _ => "content-or-mode-drift",
    })
}

fn compare(
    record: &Record,
    recorded: &Map<String, Value>,
    current: &Map<String, Value>,
    selection: &'static str,
    observations: &mut Vec<Observation>,
) {
    let paths: BTreeSet<&String> = recorded.keys().chain(current.keys()).collect();
    for path in paths {
        let artifact = selection == "artifact";
        if let Some(reason) = drift(recorded.get(path), current.get(path), artifact) {
            observations.push(Observation {
                branch_id: record.branch_id.clone(),
                selection,
                path: path.clone(),
                reason,
                step_id: record.step_id.clone(),
                snapshot_path: record.artifact_path.clone(),
            });
        }
    }
}

#[derive(Default)]
struct Aggregate {
    reasons: Vec<&'static str>,
    occurrences: Vec<(String, String, &'static str)>,
}

impl Aggregate {
    fn json(&self, key: &(String, &str, String), details: bool) -> Value {
        let (Some(first), Some(last)) = (self.occurrences.first(), self.occurrences.last()) else {
            return Value::Null;
        };
        let mut value = json!({
            "branchId": key.0,
            "selection": key.1,
            "path": key.2,
            "reason": first.2,
            "reasons": self.reasons,
            "occurrences": self.occurrences.len(),
            "firstStepId": first.0,
            "lastStepId": last.0,
            "firstSnapshotPath": first.1,
            "lastSnapshotPath": last.1,
        });
        if details {
            value["occurrenceDetails"] = self
                .occurrences
                .iter()
                .map(|(step, snapshot, reason)| {
                    json!({"stepId": step, "snapshotPath": snapshot, "reason": reason})
                })
                .collect();
        }
        value
    }
}

fn reduce_diagnostic(failure: SnapshotFailure, branch: Option<&str>, step: &str) -> Value {
    failure
        .describe_filesystem("fanout reduce could not re-observe the tree")
        .at(branch, step, Some("reduce"))
        .diagnostic(step)
}

fn unreadable_evidence(name: &str, reason: &str) -> Value {
    let failure = SnapshotFailure::new(FailureCode::ProviderError, reason).path(name);
    reduce_diagnostic(failure, None, "reduce")
}

impl EvidenceStore {
    /// Compare every recorded capture with the current tree and write the full
    /// observation list to `observations.json`. A record that cannot be read or
    /// re-observed is reported under `reduceFailures` instead of aborting.
    ///
    /// # Errors
    /// Fails only when the evidence directory itself cannot be listed.
    pub fn reduce(&self, observation_inline_limit: Option<u64>) -> Result<Value, SnapshotFailure> {
        let inline_limit = observation_inline_limit
            .unwrap_or(DEFAULT_OBSERVATION_INLINE_LIMIT)
            .min(MAX_OBSERVATION_INLINE_LIMIT);
        let names = self.directory.names_at("").map_err(|error| {
            SnapshotFailure::new(
                FailureCode::ProviderError,
                format!("fanout evidence directory could not be listed: {error}"),
            )
            .at(None, "reduce", None)
        })?;
        let mut outcomes = Vec::new();
        let mut capture_failures = Vec::new();
        let mut reduce_failures = Vec::new();
        for name in &names {
            if name.starts_with(RECORD_PREFIX) {
                match self.reduce_record(name) {
                    Ok(outcome) => outcomes.push(outcome),
                    Err(failure) => reduce_failures.push(failure),
                }
            } else if name.starts_with(FAILURE_PREFIX) {
                let diagnostic = parse_name(name, FAILURE_PREFIX)
                    .and_then(|_| self.directory.read_file(name, RECORD_BYTE_LIMIT).ok())
                    .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
                    .filter(Value::is_object);
                match diagnostic {
                    Some(diagnostic) => capture_failures.push(diagnostic),
                    None => reduce_failures.push(unreadable_evidence(
                        name,
                        "fanout capture failure diagnostic is unreadable",
                    )),
                }
            }
        }
        capture_failures.extend(
            self.unpersisted
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .iter()
                .cloned(),
        );
        outcomes.sort_by(|a, b| a.order.cmp(&b.order));

        let mut artifact_paths = Vec::new();
        let mut occurrence_count = 0_usize;
        let mut aggregated: BTreeMap<(String, &str, String), Aggregate> = BTreeMap::new();
        for outcome in outcomes {
            artifact_paths.push(outcome.artifact_path);
            reduce_failures.extend(outcome.failure);
            for observation in outcome.observations {
                occurrence_count += 1;
                let key = (
                    observation.branch_id,
                    observation.selection,
                    observation.path,
                );
                let item = aggregated.entry(key).or_default();
                if !item.reasons.contains(&observation.reason) {
                    item.reasons.push(observation.reason);
                }
                item.occurrences.push((
                    observation.step_id,
                    observation.snapshot_path,
                    observation.reason,
                ));
            }
        }

        let mut inline = Vec::new();
        let mut full = Vec::new();
        let mut by_branch: BTreeMap<&str, (u64, u64)> = BTreeMap::new();
        for (key, item) in &aggregated {
            let counts = by_branch.entry(&key.0).or_default();
            counts.0 += 1;
            if (inline.len() as u64) < inline_limit {
                counts.1 += 1;
                inline.push(item.json(key, false));
            }
            full.push(item.json(key, true));
        }
        let counts_by_branch: Map<String, Value> = by_branch
            .into_iter()
            .map(|(branch, (total, inline))| {
                (branch.to_owned(), json!({"total": total, "inline": inline}))
            })
            .collect();

        let observations_path = match self.persist_observations(full) {
            Ok(()) => self
                .directory_path
                .join(OBSERVATIONS_FILE)
                .to_string_lossy()
                .into_owned()
                .into(),
            Err(error) => {
                let failure = SnapshotFailure::new(
                    FailureCode::ProviderError,
                    format!("fanout observations list could not be persisted: {error}"),
                )
                .path(OBSERVATIONS_FILE);
                reduce_failures.push(reduce_diagnostic(failure, None, "reduce"));
                Value::Null
            }
        };
        let mut limits = limits();
        limits["observationInline"] = inline_limit.into();
        let inline_count = inline.len();
        Ok(json!({
            "artifactPaths": artifact_paths,
            "observations": inline,
            "observationCount": aggregated.len(),
            "observationOccurrenceCount": occurrence_count,
            "inlineObservationCount": inline_count,
            "observationsTruncated": aggregated.len() > inline_count,
            "observationsPath": observations_path,
            "observationCountsByBranch": counts_by_branch,
            "hasDrift": !aggregated.is_empty(),
            "requiresSemanticReview": true,
            "observationBoundary": "workflow-node",
            "complete": reduce_failures.is_empty(),
            "captureFailures": capture_failures,
            "reduceFailures": reduce_failures,
            "limits": limits,
        }))
    }

    /// `Err` carries the diagnostic of a record that could not be read at all.
    fn reduce_record(&self, name: &str) -> Result<Outcome, Value> {
        let unreadable = || unreadable_evidence(name, "fanout evidence record is unreadable");
        let (branch_index, sequence) = parse_name(name, RECORD_PREFIX).ok_or_else(unreadable)?;
        let bytes = self
            .directory
            .read_file(name, RECORD_BYTE_LIMIT)
            .map_err(|_| unreadable())?;
        let artifact_path = self
            .directory_path
            .join(name)
            .to_string_lossy()
            .into_owned();
        let record = Record::parse(&bytes, artifact_path).ok_or_else(unreadable)?;
        let mut observations = Vec::new();
        let failure = self
            .observe_record(&record, &mut observations)
            .err()
            .map(|failure| reduce_diagnostic(failure, Some(&record.branch_id), &record.step_id));
        Ok(Outcome {
            order: (record.branch_id, branch_index, sequence),
            artifact_path: record.artifact_path,
            observations,
            failure,
        })
    }

    /// Source observations survive a later artifact failure.
    fn observe_record(
        &self,
        record: &Record,
        observations: &mut Vec<Observation>,
    ) -> Result<(), SnapshotFailure> {
        let scanner = self.scanner();
        let (current, _) = scanner.snapshot(&record.roots)?;
        compare(record, &record.files, &current, "source", observations);
        if record.artifact_roots.is_empty() {
            return Ok(());
        }
        let current = scanner.artifact_manifests(&record.artifact_roots)?;
        compare(
            record,
            &record.artifacts,
            &current,
            "artifact",
            observations,
        );
        Ok(())
    }

    fn persist_observations(
        &self,
        observations: Vec<Value>,
    ) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
        let mut value = json!({"observations": observations});
        value.sort_all_objects();
        let data = serde_json::to_vec(&value)?;
        self.directory
            .write_atomic(OBSERVATIONS_FILE, &data, 0o600)?;
        Ok(())
    }
}

/// Summarize the first reduce failure, or `None` when there is none.
#[must_use]
pub fn reduce_failure_description(evidence: &Value) -> Option<String> {
    let failures = evidence.get("reduceFailures")?.as_array()?;
    let first = failures.first()?;
    let count = failures.len();
    let Some(diagnostic) = first.as_object() else {
        return Some(format!("{count} reduce failure(s)"));
    };
    let mut parts = Vec::new();
    if let Some(reason) = diagnostic.get("reason").and_then(Value::as_str) {
        parts.push(reason.to_owned());
    }
    let fields = diagnostic_fields(diagnostic);
    if !fields.is_empty() {
        parts.push(format!("[{}]", fields.join(" ")));
    }
    if count > 1 {
        parts.push(format!("(+{} more)", count - 1));
    }
    Some(parts.join(" "))
}

#[cfg(test)]
mod canonical_tests {
    use super::*;

    #[test]
    fn observations_persist_sorted_nested_bytes() {
        let workspace = tempfile::tempdir().unwrap();
        let store = EvidenceStore::open(workspace.path(), "0123abcd").unwrap();
        let observation = serde_json::from_str(r#"{"z":{"z":1,"a":2},"a":3}"#).unwrap();
        store.persist_observations(vec![observation]).unwrap();
        let bytes = std::fs::read(store.directory_path.join(OBSERVATIONS_FILE)).unwrap();
        assert_eq!(bytes, br#"{"observations":[{"a":3,"z":{"a":2,"z":1}}]}"#);
    }
}
