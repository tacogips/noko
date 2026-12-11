//! Feature-gated access to backend decisions for the formal harness.
use std::os::fd::AsFd;

use noko_plugin_s3_core::{BackendError, BucketName, EntityTag, ObjectKey, WriteConditions};

use crate::PosixBackend;

/// Evaluate the backend's conditional write comparison.
pub fn conditions(
    etag: Option<&EntityTag>,
    if_match: Option<&EntityTag>,
    if_none_match: Option<&EntityTag>,
) -> Result<(), BackendError> {
    PosixBackend::conditions(etag, if_match, if_none_match)
}

/// Evaluate write conditions against an existing backend object.
pub fn write_conditions(
    backend: &PosixBackend,
    bucket: &BucketName,
    key: &ObjectKey,
    conditions: &WriteConditions,
) -> Result<(), BackendError> {
    backend.write_conditions(bucket, key, conditions)
}

/// Recover pending commits below a pinned directory descriptor.
pub fn recover_tree(root: impl AsFd) -> Result<(), BackendError> {
    crate::recovery::recover_tree(root)
}
