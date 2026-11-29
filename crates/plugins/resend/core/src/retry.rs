//! Resend retry policy. A retry is always made against the original URL.
use http::Method;

pub const MAX_ATTEMPTS: usize = 3;

#[must_use]
pub fn allows_retry(method: &Method, has_idempotency_key: bool) -> bool {
    *method == Method::GET
        || (has_idempotency_key
            && (*method == Method::POST || *method == Method::PATCH || *method == Method::PUT))
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    proptest! {
        #[test]
        fn delete_and_keyless_writes_are_never_retried(key in any::<bool>()) {
            prop_assert!(!allows_retry(&Method::DELETE, key));
            for method in [Method::POST, Method::PATCH, Method::PUT] {
                prop_assert!(!allows_retry(&method, false));
                prop_assert!(allows_retry(&method, true));
            }
            prop_assert!(allows_retry(&Method::GET, key));
        }
    }
}
