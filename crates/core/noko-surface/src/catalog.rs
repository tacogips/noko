use crate::{catalog_rows::ROWS, model::Operation};

/// Returns the static control-surface catalog in deterministic order.
#[must_use]
pub fn catalog() -> &'static [Operation] {
    ROWS
}
