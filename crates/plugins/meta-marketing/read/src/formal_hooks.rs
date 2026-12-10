//! Feature-gated access to policy decisions for formal comparisons.

/// Evaluate a page with the production collection budget and cursor validation.
pub fn consume_page(
    body: &[u8],
    version: &str,
    budget: &mut crate::CollectionBudget,
) -> Result<(Vec<serde_json::Value>, Option<String>), &'static str> {
    crate::collect::consume_page(body, version, budget)
}

/// Classify the actual transport error using the production retry policy.
#[must_use]
pub fn retryable_error(error: &noko_httpx::HttpxError) -> bool {
    crate::transport::retryable_error(error)
}
