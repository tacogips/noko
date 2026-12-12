//! Pure input predicates shared by catalog admission.
#![forbid(unsafe_code)]

/// Whether the identifier satisfies the workflow identifier contract.
#[must_use]
pub fn valid_workflow_id(id: &str) -> bool {
    noko_workflow::model::WorkflowId::new(id).is_ok()
}

/// Whether the input is a lowercase SHA-256 hexadecimal digest.
#[must_use]
pub fn is_hex64(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// Whether the input is already in serde_json's compact canonical representation.
#[must_use]
pub fn is_compact_json(value: &str) -> bool {
    serde_json::from_str::<serde_json::Value>(value)
        .ok()
        .and_then(|parsed| serde_json::to_string(&parsed).ok())
        .is_some_and(|compact| compact == value)
}

#[cfg(test)]
mod tests {
    use super::{is_compact_json, is_hex64, valid_workflow_id};

    #[test]
    fn workflow_admission_predicates() {
        assert!(valid_workflow_id("good-name_1"));
        assert!(!valid_workflow_id("bad..name"));
        assert!(!valid_workflow_id("bad\0name"));
        assert!(is_hex64(&"a".repeat(64)));
        assert!(!is_hex64(&"A".repeat(64)));
        assert!(is_compact_json(r#"{"a":1}"#));
        assert!(!is_compact_json(r#"{ "a": 1 }"#));
        assert!(!is_compact_json("{"));
    }
}
