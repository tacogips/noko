//! Narrow access to Clock's literal encoder and enabled gate.
use noko_plugin_apple_core::AppleError;
use noko_plugin_apple_osa::OsaRunner;
/// Encode a string as the actual JXA literal.
pub fn literal(value: &str) -> Result<String, AppleError> {
    crate::templates::literal(value)
}
/// Evaluate the actual Clock configuration gate.
pub fn enabled<R: OsaRunner + ?Sized>(clock: &crate::Clock<'_, R>) -> Result<(), AppleError> {
    clock.enabled()
}
