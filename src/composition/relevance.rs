//! TypeSafe-backed search relevance filtering.
use noko_ai_agents::{
    driver::httpturn::StreamingHttpTransport,
    utilities::typesafe::{self, Answer, Question},
};
use noko_search::relevance::{RelevanceFilter, RelevanceItem, validate_jev_output};
use noko_server::builtin_execution::typesafe_binding::TypeSafeGrant;
use std::{
    collections::{BTreeMap, BTreeSet},
    future::Future,
    pin::Pin,
    sync::Arc,
    time::Duration,
};
use tokio_util::sync::CancellationToken;

/// Question style used for candidate evaluation.
#[derive(Clone, Copy)]
pub enum RelevanceMode {
    Noul,
    Score,
}

/// Provider-backed relevance filter; the grant is supplied by the composition root.
pub struct TypeSafeRelevanceFilter {
    grant: TypeSafeGrant,
    transport: Arc<dyn StreamingHttpTransport>,
    mode: RelevanceMode,
    redactor: noko_redact::Redactor,
}
impl TypeSafeRelevanceFilter {
    /// Construct a filter from an existing host grant.
    pub fn new(
        grant: TypeSafeGrant,
        transport: Arc<dyn StreamingHttpTransport>,
        mode: RelevanceMode,
        mut redactor: noko_redact::Redactor,
    ) -> Self {
        redactor.register_secret(grant.credential.expose_secret().to_owned());
        Self {
            grant,
            transport,
            mode,
            redactor,
        }
    }
    /// Evaluate candidate snippets, rejecting provider errors rather than falling back.
    pub async fn filter_checked(
        &self,
        query: &str,
        candidates: Vec<(String, String)>,
        threshold: i32,
        cancel: &CancellationToken,
    ) -> Result<Vec<RelevanceItem>, &'static str> {
        let candidates: Vec<_> = candidates.into_iter().take(50).collect();
        if candidates.is_empty() {
            return Ok(Vec::new());
        }
        let kind = match self.mode {
            RelevanceMode::Noul => "Noul",
            RelevanceMode::Score => "Score",
        };
        if !self.grant.question_kinds.contains(kind)
            || candidates.len() > self.grant.max_items
            || self.grant.credential.expose_secret().trim().is_empty()
        {
            return Err("Jev is not configured for this mode");
        }
        let ids: BTreeSet<_> = candidates.iter().map(|(id, _)| id.clone()).collect();
        let mut questions = BTreeMap::new();
        let mut state = Vec::new();
        // Every score question uses the same rubric, so scores are comparable.
        let rubric = vec![
            serde_json::json!("not relevant"),
            serde_json::json!("highly relevant"),
        ];
        for (id, snippet) in candidates {
            let redacted = self.redactor.redact_str(&snippet);
            let end = redacted.floor_char_boundary(redacted.len().min(2048));
            state.push(serde_json::json!({"id":id, "snippet":&redacted[..end]}));
            let instructions =
                serde_json::json!(format!("How relevant is candidate {id} to the query?"));
            let question = match self.mode {
                RelevanceMode::Noul => Question::Noul {
                    instructions,
                    criteria: None,
                },
                RelevanceMode::Score => Question::Score {
                    instructions,
                    criteria: rubric.clone(),
                },
            };
            questions.insert(id, question);
        }
        let req = typesafe::Request {
            model: "jev-1.14".into(),
            state: serde_json::json!({"query":query, "candidates":state}),
            questions,
            assets: BTreeMap::new(),
            env: BTreeMap::from([(
                "TYPESAFE_API_KEY".into(),
                self.grant.credential.expose_secret().to_owned(),
            )]),
            api_key_env: None,
            base_url: Some(self.grant.base_url.clone()),
        };
        let response = tokio::time::timeout(
            Duration::from_secs(20).min(self.grant.timeout),
            typesafe::evaluate(req, self.transport.as_ref(), cancel),
        )
        .await
        .map_err(|_| "Jev request timed out")?
        .map_err(|_| "Jev request failed")?;
        let items = response.answers.into_iter().filter_map(|(id, answer)| {
            let score = match answer {
                Answer::Noul { noul } => noul,
                Answer::Score { score, .. } => score,
                _ => return None,
            };
            Some(RelevanceItem {
                id,
                score_milli: (score * 1000.0).round() as i32,
            })
        });
        let mut valid = validate_jev_output(&ids, threshold, items);
        valid.sort_by(|a, b| {
            b.score_milli
                .cmp(&a.score_milli)
                .then_with(|| a.id.cmp(&b.id))
        });
        Ok(valid)
    }
}
impl RelevanceFilter for TypeSafeRelevanceFilter {
    fn filter_and_rerank<'a>(
        &'a self,
        query: &'a str,
        candidates: Vec<RelevanceItem>,
        threshold: i32,
    ) -> Pin<Box<dyn Future<Output = Vec<RelevanceItem>> + Send + 'a>> {
        Box::pin(async move {
            self.filter_checked(
                query,
                candidates
                    .into_iter()
                    .map(|c| (c.id, String::new()))
                    .collect(),
                threshold,
                &CancellationToken::new(),
            )
            .await
            .unwrap_or_default()
        })
    }
}
