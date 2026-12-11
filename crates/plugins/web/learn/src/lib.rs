#![forbid(unsafe_code)]
//! Bounded strategy learning and feed discovery.

use url::Url;

/// A learning failure.
#[derive(Debug, thiserror::Error)]
pub enum LearnError {
    #[error("no strategy was accepted")]
    Exhausted,
    #[error("invalid source URL")]
    InvalidUrl,
    #[error("learning provider failed: {0}")]
    Provider(String),
}

/// Propose and validate candidates for at most `rounds` attempts.
pub fn learn<T>(
    rounds: usize,
    mut propose: impl FnMut(usize, Option<&str>) -> Result<T, LearnError>,
    mut validate: impl FnMut(&T) -> Result<(), String>,
) -> Result<T, LearnError> {
    let mut feedback = None;
    for round in 0..rounds {
        let candidate = propose(round, feedback.as_deref())?;
        match validate(&candidate) {
            Ok(()) => return Ok(candidate),
            Err(error) => feedback = Some(error),
        }
    }
    Err(LearnError::Exhausted)
}

/// A caller-supplied provider for structured strategy proposals.
pub trait ProposalProvider {
    /// Return a proposed strategy for the prompt.
    fn propose(&self, prompt: &str) -> Result<serde_json::Value, String>;
}

/// Ask a provider for a validated proposal, supplying feedback on failed rounds.
pub fn learn_with_provider(
    provider: &dyn ProposalProvider,
    prompt: &str,
    rounds: usize,
    mut validate: impl FnMut(&serde_json::Value) -> Result<(), String>,
) -> Result<serde_json::Value, LearnError> {
    learn(
        rounds,
        |_, feedback| {
            let request = match feedback {
                Some(reason) => format!("{prompt}\nPrevious proposal failed: {reason}"),
                None => prompt.to_owned(),
            };
            provider.propose(&request).map_err(LearnError::Provider)
        },
        |proposal| validate(proposal),
    )
}

/// Find alternate RSS/Atom URLs relative to a page URL, preserving document order.
pub fn discover_feeds(base: &str, html: &str) -> Result<Vec<Url>, LearnError> {
    let base = Url::parse(base).map_err(|_| LearnError::InvalidUrl)?;
    static TAG: std::sync::LazyLock<Result<regex::Regex, regex::Error>> =
        std::sync::LazyLock::new(|| regex::Regex::new(r"(?is)<link\b([^>]*)>"));
    static ATTRS: std::sync::LazyLock<Result<regex::Regex, regex::Error>> =
        std::sync::LazyLock::new(|| {
            regex::Regex::new(
                r#"(?i)([a-z_:][a-z0-9_:.-]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#,
            )
        });
    let tag = TAG.as_ref().map_err(|_| LearnError::InvalidUrl)?;
    let attrs = ATTRS.as_ref().map_err(|_| LearnError::InvalidUrl)?;
    let mut found = Vec::new();
    for element in tag.captures_iter(html) {
        let Some(fragment) = element.get(1) else {
            continue;
        };
        let mut rel = "";
        let mut kind = "";
        let mut href = "";
        for a in attrs.captures_iter(fragment.as_str()) {
            let (Some(key), Some(value)) =
                (a.get(1), a.get(2).or_else(|| a.get(3)).or_else(|| a.get(4)))
            else {
                continue;
            };
            if key.as_str().eq_ignore_ascii_case("rel") {
                rel = value.as_str();
            } else if key.as_str().eq_ignore_ascii_case("type") {
                kind = value.as_str();
            } else if key.as_str().eq_ignore_ascii_case("href") {
                href = value.as_str();
            }
        }
        if rel
            .split_whitespace()
            .any(|r| r.eq_ignore_ascii_case("alternate"))
            && (kind.eq_ignore_ascii_case("application/rss+xml")
                || kind.eq_ignore_ascii_case("application/atom+xml"))
            && let Ok(url) = base.join(href)
            && matches!(url.scheme(), "http" | "https")
            && !found.contains(&url)
        {
            found.push(url);
        }
    }
    Ok(found)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn retries_with_validation_feedback() {
        let result = learn(
            3,
            |round, feedback| {
                if round == 1 {
                    assert_eq!(feedback, Some("invalid"));
                }
                Ok(round)
            },
            |candidate| {
                if *candidate == 1 {
                    Ok(())
                } else {
                    Err("invalid".into())
                }
            },
        )
        .unwrap();
        assert_eq!(result, 1);
    }
    #[test]
    fn provider_receives_validation_feedback() {
        struct Provider(std::cell::Cell<usize>);
        impl ProposalProvider for Provider {
            fn propose(&self, prompt: &str) -> Result<serde_json::Value, String> {
                let attempt = self.0.get();
                self.0.set(attempt + 1);
                if attempt == 1 {
                    assert!(prompt.contains("Previous proposal failed: bad candidate"));
                }
                Ok(serde_json::json!({"attempt": attempt}))
            }
        }
        let provider = Provider(std::cell::Cell::new(0));
        let result = learn_with_provider(&provider, "propose", 2, |value| {
            if value["attempt"] == 0 {
                Err("bad candidate".into())
            } else {
                Ok(())
            }
        })
        .unwrap();
        assert_eq!(result["attempt"], 1);
    }
    #[test]
    fn feed_discovery_preserves_first_occurrence_order() {
        let html = "<link rel='alternate' type='application/rss+xml' href='/first'><link rel='alternate' type='application/atom+xml' href='/second'><link rel='alternate' type='application/rss+xml' href='/first'>";
        let feeds = discover_feeds("https://example.test/", html).unwrap();
        assert_eq!(
            feeds.iter().map(|url| url.path()).collect::<Vec<_>>(),
            ["/first", "/second"]
        );
    }
    #[test]
    fn discovers_only_alternate_feeds() {
        let feeds = discover_feeds("https://example.com/path/", "<link rel='alternate' type='application/atom+xml' href='../feed'><link rel='stylesheet' type='application/rss+xml' href='/ignored'>").unwrap();
        assert_eq!(feeds[0].as_str(), "https://example.com/feed");
        assert_eq!(feeds.len(), 1);
    }
}
