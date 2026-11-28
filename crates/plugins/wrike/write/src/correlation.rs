/// Builds a correlation marker accepted by the specialist tracker.
pub fn correlation_marker(event_id: &str) -> Option<String> {
    if event_id.is_empty() || event_id.chars().any(|c| c.is_control() || c == ']') {
        return None;
    }
    Some(format!("[noko-correlation:{event_id}]"))
}

/// Recognizes both current and legacy tracker markers.
pub fn has_correlation(description: &str, event_id: &str) -> bool {
    correlation_marker(event_id).is_some_and(|marker| {
        description.contains(&marker)
            || description.contains(&format!("[riela-correlation:{event_id}]"))
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn accepts_exact_current_and_legacy_markers() {
        assert!(has_correlation("[noko-correlation:abc]", "abc"));
        assert!(has_correlation("[riela-correlation:abc]", "abc"));
        assert!(!has_correlation("[noko-correlation:abc1]", "abc"));
        assert!(!has_correlation("[noko-correlation:]", ""));
    }
}
