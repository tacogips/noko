//! Narrow access to native TCC status classification.
/// Map a platform permission code to its actual state.
pub fn code_state(code: i64) -> crate::PermissionState {
    crate::platform::permissions::code_state(code)
}
