//! Test-only access to the production I/O cause classifier.

/// Classify an error using the Calendar writer classifier.
pub fn io_cause(error: &(dyn std::error::Error + 'static)) -> noko_plugin_gcal_core::Cause {
    crate::io_cause(error)
}
