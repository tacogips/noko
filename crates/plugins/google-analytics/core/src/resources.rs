//! Validation of API resource paths against explicit templates.

#[must_use]
pub fn matches_resource_pattern(value: &str, patterns: &[&str]) -> bool {
    if value.is_empty() || value.len() > 1024 {
        return false;
    }
    let segments: Vec<_> = value.split('/').collect();
    if segments.iter().any(|segment| {
        segment.is_empty()
            || segment.len() > 128
            || matches!(*segment, "." | "..")
            || !segment
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"._~-".contains(&c))
    }) {
        return false;
    }
    patterns.iter().any(|pattern| {
        let parts: Vec<_> = pattern.split('/').collect();
        parts.len() == segments.len()
            && parts.iter().zip(&segments).all(|(part, segment)| {
                (part.starts_with('{') && part.ends_with('}')) || part == segment
            })
    })
}
