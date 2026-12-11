//! Narrow access to private command decoding for differential verification.

/// Report whether a writer mutation command is accepted.
pub fn mutation(command: &[String]) -> bool {
    super::mutation(command).is_ok()
}
