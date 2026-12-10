//! Narrow access to Notes' JXA literal encoder.
/// Encode a string using the actual Notes template encoder.
pub fn literal(value: &str) -> String {
    crate::templates::literal(value)
}
