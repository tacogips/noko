use noko_httpx::Outcome;
use noko_plugin_ganalytics_core::failure::{
    FailureCode, ResponseCompletion, analytics_map_failure,
};

#[test]
fn distinguishes_dispatch_and_incomplete_responses() {
    let map = |outcome, status, state| analytics_map_failure(false, false, outcome, status, state);
    let pre = map(
        Outcome::NotDispatched,
        None,
        ResponseCompletion::IncompleteCancelled,
    );
    assert!(!pre.outcome_unknown && !pre.resend);
    let post = map(
        Outcome::Unknown,
        None,
        ResponseCompletion::IncompleteCancelled,
    );
    assert!(post.outcome_unknown && !post.resend);
    for state in [
        ResponseCompletion::IncompleteSinkIo,
        ResponseCompletion::IncompleteCancelled,
        ResponseCompletion::IncompleteBodyIo,
    ] {
        let result = map(Outcome::Rejected, Some(200), state);
        assert!(result.outcome_unknown && !result.resend);
        assert_eq!(
            result.code,
            if state == ResponseCompletion::IncompleteSinkIo {
                FailureCode::FileOperationFailed
            } else {
                FailureCode::TransportFailed
            }
        );
        assert!(
            !analytics_map_failure(true, false, Outcome::Rejected, Some(200), state)
                .outcome_unknown
        );
    }
}

#[test]
fn refresh_is_single_and_status_uncertainty_is_conservative() {
    let first = analytics_map_failure(
        false,
        false,
        Outcome::Rejected,
        Some(401),
        ResponseCompletion::Complete,
    );
    assert_eq!(first.code, FailureCode::RefreshAndResend);
    assert!(first.resend && !first.outcome_unknown);
    let second = analytics_map_failure(
        false,
        true,
        Outcome::Rejected,
        Some(401),
        ResponseCompletion::Complete,
    );
    assert_eq!(second.code, FailureCode::AuthenticationFailed);
    assert!(!second.resend && !second.outcome_unknown);
    for status in [429, 500, 503, 302] {
        let result = analytics_map_failure(
            false,
            true,
            Outcome::Rejected,
            Some(status),
            ResponseCompletion::Complete,
        );
        assert!(result.outcome_unknown && !result.resend);
    }
    for status in [400, 403, 404, 409, 422] {
        let result = analytics_map_failure(
            false,
            true,
            Outcome::Rejected,
            Some(status),
            ResponseCompletion::Complete,
        );
        assert!(!result.outcome_unknown && !result.resend);
    }
}

#[test]
fn uncertain_failure_has_recovery_and_status_codes_have_expected_exits() {
    use noko_plugin_ganalytics_core::errors::{ErrorCode, provider_error};
    let result = analytics_map_failure(
        false,
        false,
        Outcome::Unknown,
        None,
        ResponseCompletion::IncompleteCancelled,
    );
    assert!(
        result
            .recovery()
            .unwrap()
            .contains("Confirm the current state")
    );
    assert_eq!(provider_error(400), ErrorCode::ValidationError);
    assert_eq!(provider_error(403).exit_code(), 4);
    assert_eq!(provider_error(401).exit_code(), 3);
    assert_eq!(provider_error(503).exit_code(), 5);
    assert_eq!(ErrorCode::FileOperationFailed.exit_code(), 6);
}
