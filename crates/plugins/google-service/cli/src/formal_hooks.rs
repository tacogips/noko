//! Feature-gated access to the production token scrubber.

/// Scrub token occurrences from a JSON value, including object keys.
pub fn scrub_token(
    value: &mut serde_json::Value,
    token: &str,
) -> Result<(), noko_redact::RedactionFailure> {
    let serialized = value.to_string();
    let redacted = super::scrub_token(&serialized, token)?;
    *value = serde_json::from_str(&redacted).map_err(|_| noko_redact::RedactionFailure)?;
    Ok(())
}

/// Poll an initial response with an injected clock and transport.
pub async fn finish_with<F, Fut>(
    initial: &str,
    token: &str,
    clock: &dyn noko_clock::Clock,
    send: F,
) -> Result<String, &'static str>
where
    F: FnMut(http::Request<bytes::Bytes>) -> Fut,
    Fut: std::future::Future<Output = Result<String, &'static str>>,
{
    super::operation_poll::finish_with(initial, token, clock, send).await
}

/// Exercise the production project-bound poller with an injected transport.
pub async fn finish_for_project<F, Fut>(
    initial: &str,
    token: &str,
    project: &str,
    clock: &dyn noko_clock::Clock,
    send: F,
) -> Result<String, String>
where
    F: FnMut(http::Request<bytes::Bytes>) -> Fut,
    Fut: std::future::Future<Output = Result<String, &'static str>>,
{
    super::operation_poll::finish_for_project(initial, token, project, clock, send).await
}
