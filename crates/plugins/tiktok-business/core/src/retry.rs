//! Conservative classification of transport failures before retrying requests.
use std::time::Duration;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Stage {
    None,
    Dns,
    Connect,
    Tls,
    RequestWriting,
    ResponseReading,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Cause {
    BadUrl,
    Timeout,
    Offline,
    ConnectionRefused,
    Reset,
    Other,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Class {
    PreDispatchPermanent,
    PreDispatchTransient,
    UnknownTransient,
    UnknownPermanent,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    SafeRead,
    Write,
}

pub const MAX_ATTEMPTS: u32 = 3;

#[must_use]
pub const fn classify(stage: Stage, cause: Cause) -> Class {
    if matches!((stage, cause), (Stage::None, Cause::BadUrl)) {
        Class::PreDispatchPermanent
    } else if matches!(cause, Cause::Timeout) {
        Class::UnknownTransient
    } else if matches!(cause, Cause::Offline)
        || matches!(stage, Stage::Dns)
        || matches!((stage, cause), (Stage::Connect, Cause::ConnectionRefused))
    {
        Class::PreDispatchTransient
    } else if matches!(
        (stage, cause),
        (Stage::RequestWriting | Stage::ResponseReading, Cause::Reset)
    ) {
        Class::UnknownTransient
    } else {
        Class::UnknownPermanent
    }
}

#[must_use]
pub const fn allows_retry(mode: Mode, class: Class, attempts: u32) -> bool {
    attempts < MAX_ATTEMPTS
        && match class {
            Class::PreDispatchTransient => true,
            Class::UnknownTransient => matches!(mode, Mode::SafeRead),
            _ => false,
        }
}

#[must_use]
pub const fn allows_http_retry(mode: Mode, status: u16, attempts: u32) -> bool {
    attempts < MAX_ATTEMPTS
        && matches!(mode, Mode::SafeRead)
        && (status == 408 || status == 429 || (status >= 500 && status < 600))
}

/// Delay after the given one-based attempt, if another attempt is permitted.
#[must_use]
pub const fn backoff(attempts: u32) -> Option<Duration> {
    match attempts {
        1 => Some(Duration::from_millis(200)),
        2 => Some(Duration::from_millis(400)),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    proptest! {
        #[test]
        fn timeout_is_never_retried_for_writes(stage_index in 0usize..6, attempts in 1u32..=5) {
            let stage = [Stage::None, Stage::Dns, Stage::Connect, Stage::Tls, Stage::RequestWriting, Stage::ResponseReading][stage_index];
            let class = classify(stage, Cause::Timeout);
            prop_assert_eq!(class, Class::UnknownTransient);
            prop_assert!(!allows_retry(Mode::Write, class, attempts));
            prop_assert_eq!(allows_retry(Mode::SafeRead, class, attempts), attempts < MAX_ATTEMPTS);
        }
    }
    #[test]
    fn all_classification_priorities() {
        assert_eq!(
            classify(Stage::None, Cause::BadUrl),
            Class::PreDispatchPermanent
        );
        assert_eq!(
            classify(Stage::Dns, Cause::Timeout),
            Class::UnknownTransient
        );
        assert_eq!(
            classify(Stage::Tls, Cause::Offline),
            Class::PreDispatchTransient
        );
        assert_eq!(
            classify(Stage::Dns, Cause::Other),
            Class::PreDispatchTransient
        );
        assert_eq!(
            classify(Stage::Connect, Cause::ConnectionRefused),
            Class::PreDispatchTransient
        );
        for stage in [Stage::RequestWriting, Stage::ResponseReading] {
            let class = classify(stage, Cause::Reset);
            assert_eq!(class, Class::UnknownTransient);
            assert!(allows_retry(Mode::SafeRead, class, 1));
            assert!(!allows_retry(Mode::Write, class, 1));
        }
        assert_eq!(classify(Stage::Tls, Cause::Other), Class::UnknownPermanent);
        assert!(!allows_retry(Mode::SafeRead, Class::UnknownPermanent, 1));
    }
    #[test]
    fn predispatch_failure_retries_are_bounded() {
        for (stage, cause) in [
            (Stage::Dns, Cause::Other),
            (Stage::Connect, Cause::ConnectionRefused),
        ] {
            let class = classify(stage, cause);
            assert_eq!(class, Class::PreDispatchTransient);
            assert!(allows_retry(Mode::Write, class, 1));
            assert!(allows_retry(Mode::Write, class, 2));
            assert!(!allows_retry(Mode::Write, class, 3));
        }
        assert_eq!(backoff(1), Some(Duration::from_millis(200)));
        assert_eq!(backoff(2), Some(Duration::from_millis(400)));
        assert_eq!(backoff(3), None);
    }
    #[test]
    fn timeout_overlap_and_predispatch_attempt_counts() {
        fn attempts(stage: Stage, cause: Cause) -> u32 {
            let mut attempts = 0;
            loop {
                attempts += 1;
                if !allows_retry(Mode::Write, classify(stage, cause), attempts) {
                    return attempts;
                }
            }
        }
        assert_eq!(attempts(Stage::Dns, Cause::Timeout), 1);
        assert_eq!(attempts(Stage::Connect, Cause::Timeout), 1);
        assert_eq!(attempts(Stage::Dns, Cause::Other), 3);
        assert_eq!(attempts(Stage::Connect, Cause::ConnectionRefused), 3);
    }
    #[test]
    fn http_response_never_retries_writes() {
        for status in [408, 429, 500, 599] {
            assert!(allows_http_retry(Mode::SafeRead, status, 1));
            assert!(!allows_http_retry(Mode::Write, status, 1));
        }
        assert!(!allows_http_retry(Mode::SafeRead, 400, 1));
        assert!(!allows_http_retry(Mode::SafeRead, 500, 3));
    }
}
