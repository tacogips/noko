#![forbid(unsafe_code)]

/// Require a verbatim confirmation of the target before deletion.
pub fn confirm_delete(target: &str, confirmation: &str) -> Result<(), &'static str> {
    if !target.is_empty() && confirmation == target {
        Ok(())
    } else {
        Err("Confirmation must exactly match the target resource.")
    }
}
