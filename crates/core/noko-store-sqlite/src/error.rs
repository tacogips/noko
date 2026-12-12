//! Error helpers shared by every module of the store.

use noko_session::StoreError;

/// Wrap any displayable backend failure as [`StoreError::Backend`].
pub(crate) fn backend(error: impl std::fmt::Display) -> StoreError {
    StoreError::Backend(error.to_string())
}
