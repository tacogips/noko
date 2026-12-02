//! Validated relevance-filter output and a deterministic offline implementation.

use std::collections::BTreeSet;
use std::future::Future;
use std::pin::Pin;

/// An identifier and integer relevance score on the inclusive 0–1000 scale.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct RelevanceItem {
    pub id: String,
    pub score_milli: i32,
}

/// Keep only authorized candidates with valid scores meeting the threshold.
///
/// This enforces `TaskKnowledgeModel.jev_output_rejects_out_of_range_and_injected_ids`.
#[must_use]
pub fn validate_jev_output(
    authorized_ids: &BTreeSet<String>,
    min_score_milli: i32,
    items: impl IntoIterator<Item = RelevanceItem>,
) -> Vec<RelevanceItem> {
    items
        .into_iter()
        .filter(|item| {
            (0..=1000).contains(&item.score_milli)
                && item.score_milli >= min_score_milli
                && authorized_ids.contains(&item.id)
        })
        .collect()
}

/// Optional asynchronous candidate filtering and reranking.
pub trait RelevanceFilter: Send + Sync {
    fn filter_and_rerank<'a>(
        &'a self,
        query: &'a str,
        candidates: Vec<RelevanceItem>,
        min_score_milli: i32,
    ) -> Pin<Box<dyn Future<Output = Vec<RelevanceItem>> + Send + 'a>>;
}

/// Offline deterministic filter that orders by score and then identifier.
#[derive(Clone, Copy, Debug, Default)]
pub struct MockRelevanceFilter;

impl RelevanceFilter for MockRelevanceFilter {
    fn filter_and_rerank<'a>(
        &'a self,
        _query: &'a str,
        candidates: Vec<RelevanceItem>,
        min_score_milli: i32,
    ) -> Pin<Box<dyn Future<Output = Vec<RelevanceItem>> + Send + 'a>> {
        Box::pin(async move {
            let ids = candidates.iter().map(|item| item.id.clone()).collect();
            let mut valid = validate_jev_output(&ids, min_score_milli, candidates);
            valid.sort_by(|a, b| {
                b.score_milli
                    .cmp(&a.score_milli)
                    .then_with(|| a.id.cmp(&b.id))
            });
            valid
        })
    }
}
