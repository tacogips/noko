//! Fail-closed mapping of a single HTTP mutation failure.
use std::{error::Error, io};

use noko_httpx::HttpxError;

use crate::{MutationDecision, MutationFailure, TransportCause, mutation_retry_decision};

/// The action the caller may take after a failed mutation attempt.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MutationTransportResult {
    Retry,
    Stop,
    OutcomeUnknown,
    ProviderApiError,
    Cancelled,
}

/// Map an HTTP error without assuming a failure occurred before dispatch.
#[must_use]
pub fn classify_mutation_error(
    error: &HttpxError,
    attempt: usize,
    max_retries: usize,
) -> MutationTransportResult {
    match error {
        HttpxError::RedirectRefused { .. } => MutationTransportResult::ProviderApiError,
        HttpxError::Cancelled => MutationTransportResult::Cancelled,
        HttpxError::Transport { failure, source } => {
            if !failure.not_dispatched() {
                return MutationTransportResult::OutcomeUnknown;
            }
            let input = MutationFailure {
                status: failure.status,
                not_dispatched: true,
                observed_stage: failure.last_stage,
                cause: classify_cause(source.as_ref()),
                rate_limit_403: false,
                retry_after_seconds: None,
            };
            match mutation_retry_decision(input, attempt, max_retries) {
                MutationDecision::Retry => MutationTransportResult::Retry,
                MutationDecision::Stop => MutationTransportResult::Stop,
                MutationDecision::OutcomeUnknown => MutationTransportResult::OutcomeUnknown,
            }
        }
        // These errors do not prove that a mutation was not dispatched.
        HttpxError::BodyTooLarge { .. } | HttpxError::SsrfBlocked { .. } | HttpxError::Body(_) => {
            MutationTransportResult::OutcomeUnknown
        }
    }
}

fn classify_cause(mut source: &(dyn Error + 'static)) -> TransportCause {
    let mut candidate = TransportCause::Other;
    loop {
        if source.is::<tokio::time::error::Elapsed>() {
            return TransportCause::Timeout;
        }
        if let Some(error) = source.downcast_ref::<io::Error>() {
            let cause = match error.kind() {
                io::ErrorKind::TimedOut => TransportCause::Timeout,
                io::ErrorKind::Interrupted => TransportCause::Canceled,
                io::ErrorKind::ConnectionReset
                | io::ErrorKind::ConnectionAborted
                | io::ErrorKind::BrokenPipe
                | io::ErrorKind::UnexpectedEof => TransportCause::Reset,
                io::ErrorKind::ConnectionRefused => TransportCause::ConnectionRefused,
                io::ErrorKind::NetworkUnreachable | io::ErrorKind::HostUnreachable => {
                    TransportCause::NetworkUnreachable
                }
                io::ErrorKind::NotFound => TransportCause::NoSuchHost,
                io::ErrorKind::WouldBlock => TransportCause::DnsTemporary,
                _ => TransportCause::Other,
            };
            if matches!(
                cause,
                TransportCause::Timeout | TransportCause::Canceled | TransportCause::Reset
            ) {
                return cause;
            }
            if cause != TransportCause::Other {
                candidate = cause;
            }
        }
        match source.source() {
            Some(next) => source = next,
            None => return candidate,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_httpx::{DispatchTracker, ErrInfo, Event, RedirectRefusalReason, Stage};

    fn transport(tracker: &DispatchTracker, kind: io::ErrorKind, dns: bool) -> HttpxError {
        HttpxError::Transport {
            failure: tracker.classify(
                None,
                Some(ErrInfo {
                    is_dns: dns,
                    is_context: false,
                }),
            ),
            source: Box::new(io::Error::from(kind)),
        }
    }

    fn observed(event: Event) -> DispatchTracker {
        let mut tracker = DispatchTracker {
            observer_attached: true,
            https: true,
            ..Default::default()
        };
        tracker.run([Event::AttemptStart, event]);
        tracker
    }

    #[test]
    fn observed_connect_refusal_uses_last_stage_not_https_fallback() {
        let error = transport(
            &observed(Event::ConnectDone(false)),
            io::ErrorKind::ConnectionRefused,
            false,
        );
        let HttpxError::Transport { failure, .. } = &error else {
            panic!("expected transport failure")
        };
        assert_eq!(failure.stage, Stage::Tls);
        assert_eq!(failure.last_stage, Stage::Connect);
        assert_eq!(
            classify_mutation_error(&error, 0, 3),
            MutationTransportResult::Retry
        );
        assert_eq!(
            classify_mutation_error(&error, 3, 3),
            MutationTransportResult::Stop
        );
    }

    #[test]
    fn unknown_dispatch_terminal_causes_and_tls_fail_closed() {
        let unobserved = DispatchTracker {
            https: true,
            ..Default::default()
        };
        let error = transport(&unobserved, io::ErrorKind::NotFound, true);
        assert_eq!(
            classify_mutation_error(&error, 0, 3),
            MutationTransportResult::OutcomeUnknown
        );
        for event in [Event::DnsDone(false), Event::ConnectDone(false)] {
            for kind in [
                io::ErrorKind::Interrupted,
                io::ErrorKind::TimedOut,
                io::ErrorKind::ConnectionReset,
            ] {
                let error = transport(&observed(event), kind, false);
                assert_eq!(
                    classify_mutation_error(&error, 0, 3),
                    MutationTransportResult::OutcomeUnknown
                );
            }
        }
        let error = transport(
            &observed(Event::TlsFailed),
            io::ErrorKind::ConnectionRefused,
            false,
        );
        assert_eq!(
            classify_mutation_error(&error, 0, 3),
            MutationTransportResult::OutcomeUnknown
        );
    }

    #[test]
    fn redirect_and_cancellation_are_terminal() {
        let redirect = HttpxError::RedirectRefused {
            reason: RedirectRefusalReason::DifferentOrigin,
        };
        assert_eq!(
            classify_mutation_error(&redirect, 0, 3),
            MutationTransportResult::ProviderApiError
        );
        assert_eq!(
            classify_mutation_error(&HttpxError::Cancelled, 0, 3),
            MutationTransportResult::Cancelled
        );
    }
}
