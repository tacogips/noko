//! Host-independent limits and display projection for web and Ask.
use noko_redact::Redactor;
use regex::{Regex, RegexSet};
use serde_json::Value;
use std::sync::OnceLock;

pub(super) const DEFINITION_LIMIT: usize = 512 * 1024;
const DEFINITION_DEPTH: usize = 10;
const DISPLAY_LIMIT: usize = 2_048;

pub(super) fn definition_fits(value: &Value) -> bool {
    fn bounded(value: &Value, depth: usize) -> bool {
        depth <= DEFINITION_DEPTH
            && match value {
                Value::Array(items) => items.iter().all(|item| bounded(item, depth + 1)),
                Value::Object(items) => items.values().all(|item| bounded(item, depth + 1)),
                _ => true,
            }
    }
    value.is_object() && bounded(value, 1)
}

pub(super) fn references_fit(value: &Value) -> bool {
    [
        ("nodes", "nodeFile"),
        ("nodeRegistry", "nodeFile"),
        ("steps", "stepFile"),
    ]
    .into_iter()
    .all(|(items, reference)| {
        value[items].as_array().is_none_or(|items| {
            items.iter().all(|item| match item.get(reference) {
                None | Some(Value::Null) => true,
                Some(Value::String(path)) => noko_fsafe::valid_rel(path),
                Some(_) => false,
            })
        })
    })
}

pub(super) fn display_text(value: &str, redactor: &Redactor, authoring: bool) -> Option<String> {
    static SENSITIVE: OnceLock<RegexSet> = OnceLock::new();
    static ABSOLUTE_PATH: OnceLock<Regex> = OnceLock::new();
    let sensitive = SENSITIVE.get_or_init(|| {
        RegexSet::new([
            r"(?i)(authorization|bearer|token|secret|password|api[_-]?key|access[_-]?key|private[ _-]?key)",
            r"-----BEGIN [A-Z ]*PRIVATE KEY-----",
            r"[A-Za-z][A-Za-z0-9+.-]*://[^/\s:@]+:[^/\s@]+@",
            r"(?i)\b(?:sk|pk|ghp|github_pat|xox[baprs]|AIza|AKIA)[-_]?[A-Za-z0-9_-]{8,}\b",
            r"\b[A-Z][A-Z0-9_]{2,}\s*=",
            r"\b[A-Za-z0-9+/_=-]{40,}\b",
        ])
        .expect("valid web display policy patterns")
    });
    let paths = ABSOLUTE_PATH.get_or_init(|| {
        Regex::new(r"(?P<boundary>^|[^A-Za-z0-9._-])/(?:[^/\s]+/)*[^/\s]*")
            .expect("valid absolute path display pattern")
    });
    let normalized = value.split_whitespace().collect::<Vec<_>>().join(" ");
    if redactor.redact_str(value) != value
        || redactor.redact_str(&normalized) != normalized
        || sensitive.is_match(&normalized)
    {
        return None;
    }
    let displayed = paths.replace_all(&normalized, "${boundary}<path>");
    if displayed.chars().count() > DISPLAY_LIMIT {
        return None;
    }
    if authoring {
        // Ask preserves safe prompt whitespace without exposing a masked path.
        return (displayed == normalized && value.chars().count() <= DISPLAY_LIMIT)
            .then(|| value.to_owned());
    }
    Some(displayed.into_owned())
}
