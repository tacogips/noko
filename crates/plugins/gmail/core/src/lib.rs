#![forbid(unsafe_code)]

pub mod client;
pub mod config;
pub mod context;
pub mod message;
pub mod preflight;
pub mod profile;
#[cfg(unix)]
pub mod token_provider;
#[cfg(unix)]
pub mod token_store;
pub mod transport;

use noko_httpx::Stage;

/// Compile-time capability tier of a Gmail executable.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GmailMode {
    Reader,
    Draft,
    Sender,
    Threads,
    MessageBox,
}

/// Operation categories used for tier authorization.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GmailOpKind {
    ReadQuery,
    CollectDigest,
    DraftMutation,
    SendMutation,
    MailboxMutation,
    IngestMutation,
}

/// Return whether this tier permits the operation.
#[must_use]
pub fn mode_allows(mode: GmailMode, op: GmailOpKind) -> bool {
    match op {
        GmailOpKind::ReadQuery | GmailOpKind::CollectDigest => true,
        GmailOpKind::DraftMutation => matches!(mode, GmailMode::Draft | GmailMode::Sender),
        GmailOpKind::SendMutation => mode == GmailMode::Sender,
        GmailOpKind::MailboxMutation => mode == GmailMode::Threads,
        GmailOpKind::IngestMutation => mode == GmailMode::MessageBox,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PreflightOutcome {
    Ok,
    ValidationError,
    CapabilityDenied,
    ResourceLimit,
}

impl PreflightOutcome {
    #[must_use]
    pub const fn exit_code(self) -> u8 {
        match self {
            Self::Ok => 0,
            Self::ValidationError | Self::ResourceLimit => 2,
            Self::CapabilityDenied => 5,
        }
    }
}

/// Apply syntax, authorization, then static request-budget checks in that order.
#[must_use]
pub fn preflight_decision(
    syntax_valid: bool,
    mode: GmailMode,
    operations: &[GmailOpKind],
    estimated_requests: usize,
) -> PreflightOutcome {
    if !syntax_valid {
        PreflightOutcome::ValidationError
    } else if operations.iter().any(|&op| !mode_allows(mode, op)) {
        PreflightOutcome::CapabilityDenied
    } else if estimated_requests > 1_000 {
        PreflightOutcome::ResourceLimit
    } else {
        PreflightOutcome::Ok
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TransportCause {
    NoSuchHost,
    DnsTemporary,
    ConnectionRefused,
    NetworkUnreachable,
    Canceled,
    Timeout,
    Reset,
    Other,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MutationDecision {
    Retry,
    Stop,
    OutcomeUnknown,
}

/// Evidence for a single mutation attempt. `observed_stage` must be the
/// transport's `DispatchFailure::last_stage`, not its inferred HTTPS stage.
#[derive(Debug, Clone, Copy)]
pub struct MutationFailure {
    pub status: Option<u16>,
    pub not_dispatched: bool,
    pub observed_stage: Stage,
    pub cause: TransportCause,
    pub rate_limit_403: bool,
    pub retry_after_seconds: Option<u64>,
}

/// Decide whether a mutation can safely be retried under D21-01.
#[must_use]
pub fn mutation_retry_decision(
    failure: MutationFailure,
    attempt: usize,
    max_retries: usize,
) -> MutationDecision {
    let within_budget = attempt < max_retries;
    if let Some(status) = failure.status {
        if (500..600).contains(&status) {
            return MutationDecision::OutcomeUnknown;
        }
        if status == 429 || (status == 403 && failure.rate_limit_403) {
            return if failure
                .retry_after_seconds
                .is_none_or(|seconds| seconds <= 60)
                && within_budget
            {
                MutationDecision::Retry
            } else {
                MutationDecision::Stop
            };
        }
        return MutationDecision::Stop;
    }
    let permitted = failure.not_dispatched
        && matches!(
            (failure.observed_stage, failure.cause),
            (
                Stage::Dns,
                TransportCause::NoSuchHost
                    | TransportCause::DnsTemporary
                    | TransportCause::NetworkUnreachable
                    | TransportCause::Other,
            ) | (
                Stage::Connect,
                TransportCause::ConnectionRefused | TransportCause::NetworkUnreachable,
            )
        );
    if !permitted {
        MutationDecision::OutcomeUnknown
    } else if within_budget {
        MutationDecision::Retry
    } else {
        MutationDecision::Stop
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn failure(stage: Stage, cause: TransportCause) -> MutationFailure {
        MutationFailure {
            status: None,
            not_dispatched: true,
            observed_stage: stage,
            cause,
            rate_limit_403: false,
            retry_after_seconds: None,
        }
    }

    #[test]
    fn tier_matrix_and_preflight_precedence() {
        use GmailMode::{Draft, MessageBox, Reader, Sender, Threads};
        use GmailOpKind::{
            CollectDigest, DraftMutation, IngestMutation, MailboxMutation, ReadQuery, SendMutation,
        };
        let modes = [Reader, Draft, Sender, Threads, MessageBox];
        let cases = [
            (ReadQuery, [true, true, true, true, true]),
            (CollectDigest, [true, true, true, true, true]),
            (DraftMutation, [false, true, true, false, false]),
            (SendMutation, [false, false, true, false, false]),
            (MailboxMutation, [false, false, false, true, false]),
            (IngestMutation, [false, false, false, false, true]),
        ];
        for (op, expected) in cases {
            for (mode, allowed) in modes.into_iter().zip(expected) {
                assert_eq!(mode_allows(mode, op), allowed);
            }
        }
        assert_eq!(
            preflight_decision(false, Reader, &[SendMutation], 1_001),
            PreflightOutcome::ValidationError
        );
        assert_eq!(
            preflight_decision(true, Reader, &[SendMutation], 1_001),
            PreflightOutcome::CapabilityDenied
        );
        assert_eq!(
            preflight_decision(true, Reader, &[ReadQuery], 1_001),
            PreflightOutcome::ResourceLimit
        );
        assert_eq!(
            preflight_decision(true, Reader, &[ReadQuery], 1_000),
            PreflightOutcome::Ok
        );
    }

    #[test]
    fn retry_requires_positive_evidence_and_safe_cause() {
        for stage in [Stage::Dns, Stage::Connect] {
            for cause in [
                TransportCause::Canceled,
                TransportCause::Timeout,
                TransportCause::Reset,
            ] {
                assert_eq!(
                    mutation_retry_decision(failure(stage, cause), 0, 3),
                    MutationDecision::OutcomeUnknown
                );
            }
        }
        let mut f = failure(Stage::Connect, TransportCause::ConnectionRefused);
        assert_eq!(mutation_retry_decision(f, 0, 3), MutationDecision::Retry);
        assert_eq!(mutation_retry_decision(f, 3, 3), MutationDecision::Stop);
        f.not_dispatched = false;
        assert_eq!(
            mutation_retry_decision(f, 0, 3),
            MutationDecision::OutcomeUnknown
        );
        f.not_dispatched = true;
        for stage in [
            Stage::None,
            Stage::Tls,
            Stage::RequestWriting,
            Stage::RequestWritten,
            Stage::Response,
        ] {
            f.observed_stage = stage;
            assert_eq!(
                mutation_retry_decision(f, 0, 3),
                MutationDecision::OutcomeUnknown
            );
        }
        for cause in [
            TransportCause::NoSuchHost,
            TransportCause::DnsTemporary,
            TransportCause::NetworkUnreachable,
            TransportCause::Other,
        ] {
            assert_eq!(
                mutation_retry_decision(failure(Stage::Dns, cause), 0, 3),
                MutationDecision::Retry
            );
        }
    }

    #[test]
    fn http_status_controls_retry_independently_of_dispatch() {
        let mut f = failure(Stage::Tls, TransportCause::Timeout);
        f.not_dispatched = false;
        f.status = Some(429);
        f.retry_after_seconds = Some(60);
        assert_eq!(mutation_retry_decision(f, 0, 3), MutationDecision::Retry);
        assert_eq!(mutation_retry_decision(f, 3, 3), MutationDecision::Stop);
        f.retry_after_seconds = Some(61);
        assert_eq!(mutation_retry_decision(f, 0, 3), MutationDecision::Stop);
        f.retry_after_seconds = None;
        assert_eq!(mutation_retry_decision(f, 0, 3), MutationDecision::Retry);
        f.status = Some(403);
        assert_eq!(mutation_retry_decision(f, 0, 3), MutationDecision::Stop);
        f.rate_limit_403 = true;
        assert_eq!(mutation_retry_decision(f, 0, 3), MutationDecision::Retry);
        f.status = Some(500);
        assert_eq!(
            mutation_retry_decision(f, 0, 3),
            MutationDecision::OutcomeUnknown
        );
        f.status = Some(307);
        assert_eq!(mutation_retry_decision(f, 0, 3), MutationDecision::Stop);
    }
}

#[cfg(test)]
extern crate self as noko_plugin_gmail_core;

#[cfg(test)]
#[path = "../../../../../bins/noko-gmail-reader/src/main.rs"]
mod reader_entrypoint;

#[cfg(test)]
#[path = "../tests/support/reader_process.rs"]
mod reader_process;

#[cfg(test)]
use reader_process::test_client;
