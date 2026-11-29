//! Redact handover content before applying excerpt limits.
use noko_redact::{Redactor, is_sensitive_key};
use noko_session::outputschema::grapheme;
use serde_json::{Map, Value};

/// Explicitly supplied secret values and a generic redactor.
/// Secret material is deliberately omitted from debug output.
#[derive(Clone)]
pub struct RedactionRules {
    values: Vec<(String, String)>,
    redactor: Redactor,
}

impl std::fmt::Debug for RedactionRules {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("RedactionRules")
            .field("named_secret_count", &self.values.len())
            .finish_non_exhaustive()
    }
}

impl RedactionRules {
    /// Construct rules from injected names and values, never from ambient environment.
    #[must_use]
    pub fn new(mut redactor: Redactor, values: impl IntoIterator<Item = (String, String)>) -> Self {
        let mut values: Vec<_> = values
            .into_iter()
            .filter(|(name, value)| {
                !name.is_empty() && value.len() >= 4 && !value.trim().is_empty()
            })
            .collect();
        values.sort_by(|a, b| b.1.len().cmp(&a.1.len()).then_with(|| a.0.cmp(&b.0)));
        for (_, value) in &values {
            redactor.register_secret(value.clone());
        }
        Self { values, redactor }
    }

    /// Scrub known values before generic registered secrets.
    #[must_use]
    pub fn redact_text(&self, text: &str) -> String {
        let mut occupied = vec![false; text.len()];
        let mut starts = vec![None; text.len()];
        for (index, (_, secret)) in self.values.iter().enumerate() {
            for (start, window) in text.as_bytes().windows(secret.len()).enumerate() {
                let end = start + secret.len();
                if window == secret.as_bytes() && !occupied[start..end].iter().any(|taken| *taken) {
                    occupied[start..end].fill(true);
                    starts[start] = Some(index);
                }
            }
        }
        let mut out = String::with_capacity(text.len());
        let mut offset = 0;
        while offset < text.len() {
            if let Some(index) = starts[offset] {
                let (name, secret) = &self.values[index];
                out.push_str("<redacted:");
                if name
                    .bytes()
                    .all(|ch| ch.is_ascii_alphanumeric() || ch == b'_')
                    && !self.values.iter().any(|(_, value)| name.contains(value))
                {
                    out.push_str(name);
                }
                out.push('>');
                offset += secret.len();
            } else if let Some(ch) = text[offset..].chars().next() {
                out.push(ch);
                offset += ch.len_utf8();
            }
        }
        self.redactor.redact_str(&out)
    }

    /// Recursively scrub sensitive JSON fields and registered values.
    #[must_use]
    pub fn redact_json(&self, value: &Value) -> Value {
        match value {
            Value::String(text) => Value::String(self.redact_text(text)),
            Value::Array(items) => {
                Value::Array(items.iter().map(|item| self.redact_json(item)).collect())
            }
            Value::Object(fields) => Value::Object(
                fields
                    .iter()
                    .map(|(key, value)| {
                        let value = if is_sensitive_key(key) {
                            Value::String(format!("<redacted:{key}>"))
                        } else {
                            self.redact_json(value)
                        };
                        (key.clone(), value)
                    })
                    .collect::<Map<_, _>>(),
            ),
            _ => value.clone(),
        }
    }

    /// Redact first, then truncate to a byte ceiling at an extended-grapheme boundary.
    #[must_use]
    pub fn redact_excerpt(&self, text: &str, max_bytes: usize) -> String {
        let redacted = self.redact_text(text);
        if redacted.len() <= max_bytes {
            return redacted;
        }
        let mut cut = grapheme_boundary(&redacted, max_bytes);
        // Keep a replacement marker whole when its beginning is inside the excerpt.
        if let Some((start, end)) = redacted
            .match_indices("<redacted:")
            .filter_map(|(start, _)| {
                redacted[start..]
                    .find('>')
                    .map(|relative_end| (start, start + relative_end + 1))
            })
            .find(|(start, end)| *start < cut && *end > cut)
        {
            let marker = &redacted[start..end];
            if marker.len() <= max_bytes {
                let prefix_end = grapheme_boundary(&redacted[..start], max_bytes - marker.len());
                return format!("{}{}", &redacted[..prefix_end], marker);
            }
            cut = start;
        }
        redacted[..cut].to_owned()
    }
}

fn grapheme_boundary(text: &str, max_bytes: usize) -> usize {
    let mut cut = max_bytes.min(text.len());
    while !text.is_char_boundary(cut) {
        cut -= 1;
    }
    while cut > 0 && cut < text.len() {
        let next = text[cut..]
            .chars()
            .next()
            .map_or(cut, |ch| cut + ch.len_utf8());
        if grapheme::count(&text[..cut]) < grapheme::count(&text[..next]) {
            break;
        }
        cut = text[..cut]
            .char_indices()
            .next_back()
            .map_or(0, |(offset, _)| offset);
    }
    cut
}
