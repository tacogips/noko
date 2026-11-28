//! Pure profile validation, before resolving any credentials.
use std::collections::HashSet;

/// Validate profile uniqueness, including normalized environment names.
#[must_use]
pub fn profile_ids_are_unique<'a>(ids: impl IntoIterator<Item = &'a str>) -> bool {
    let mut literals = HashSet::new();
    let mut normalized = HashSet::new();
    ids.into_iter().all(|id| {
        let key: String = id
            .to_uppercase()
            .chars()
            .map(|ch| if ch.is_alphanumeric() { ch } else { '_' })
            .collect();
        literals.insert(id) && normalized.insert(key)
    })
}
