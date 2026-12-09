//! Secret redaction for text, bytes, and structured JSON.

mod json;
mod secret;
mod stream;

pub use stream::StreamingRedactor;

use std::fmt;

use secret::Secret;

/// Replacement for secret values.
pub const REDACTED_MARKER: &str = "[REDACTED]";
/// Default minimum length of a registered secret, in bytes.
pub const DEFAULT_MIN_SECRET_LEN: usize = 4;

/// Registered secrets used to scrub potentially sensitive output.
///
/// Every stored secret, including those held by clones, is overwritten with
/// zeros when it is dropped. The wipe is best effort: it cannot reach copies
/// made by the caller or by the operating system.
#[derive(Clone)]
pub struct Redactor {
    secrets: Vec<Secret>,
    min_secret_len: usize,
}

impl fmt::Debug for Redactor {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Redactor")
            .field("secret_count", &self.secrets.len())
            .field("min_secret_len", &self.min_secret_len)
            .finish()
    }
}

impl Default for Redactor {
    fn default() -> Self {
        Self::new()
    }
}

impl Redactor {
    /// Creates an independent, bounded redaction stream from the current secrets.
    #[must_use]
    pub fn stream(&self) -> StreamingRedactor {
        StreamingRedactor::new(self.clone())
    }

    /// Creates a redactor with the default minimum secret length.
    #[must_use]
    pub fn new() -> Self {
        Self::with_min_secret_len(DEFAULT_MIN_SECRET_LEN)
    }

    /// Creates a redactor with the specified minimum secret length in bytes.
    #[must_use]
    pub fn with_min_secret_len(min_len: usize) -> Self {
        Self {
            secrets: Vec::new(),
            min_secret_len: min_len,
        }
    }

    /// Registers a nonempty, non-whitespace secret meeting the minimum length.
    pub fn register_secret(&mut self, secret: impl Into<String>) {
        // Wrapped before the checks so that rejected values are wiped too.
        let secret = Secret::new(secret.into());
        let value = secret.as_str();
        if value.len() < self.min_secret_len
            || value.trim().is_empty()
            || self.secrets.iter().any(|known| known.as_str() == value)
        {
            return;
        }
        self.secrets.push(secret);
        self.secrets
            .sort_by_key(|s| std::cmp::Reverse(s.as_str().len()));
    }

    /// Registers explicitly supplied environment values without reading the environment.
    pub fn register_env_values(&mut self, values: impl IntoIterator<Item = String>) {
        for value in values {
            self.register_secret(value);
        }
    }

    /// Replaces registered secrets in valid UTF-8 text.
    #[must_use]
    pub fn redact_str(&self, input: &str) -> String {
        // Matching a valid UTF-8 secret in valid UTF-8 input preserves character boundaries.
        String::from_utf8_lossy(&self.redact_bytes(input.as_bytes())).into_owned()
    }

    /// Replaces registered secrets in arbitrary bytes without decoding the input.
    ///
    /// Working memory beyond the output is proportional to the number of
    /// matches, not to the length of the input.
    #[must_use]
    pub fn redact_bytes(&self, input: &[u8]) -> Vec<u8> {
        let mut output = Vec::with_capacity(input.len());
        let mut pos = 0;
        for (start, end) in self.reserve_matches(input) {
            output.extend_from_slice(&input[pos..start]);
            output.extend_from_slice(REDACTED_MARKER.as_bytes());
            pos = end;
        }
        output.extend_from_slice(&input[pos..]);
        output
    }

    /// Returns disjoint `start..end` ranges to replace, in ascending order.
    ///
    /// Ranges are reserved in descending secret length. This prevents an
    /// earlier-starting short match from splitting a longer one.
    fn reserve_matches(&self, input: &[u8]) -> Vec<(usize, usize)> {
        let mut reserved: Vec<(usize, usize)> = Vec::new();
        let mut found = Vec::new();
        for secret in &self.secrets {
            let needle = secret.as_str().as_bytes();
            let (mut pos, mut next) = (0, 0);
            while pos + needle.len() <= input.len() {
                while reserved.get(next).is_some_and(|&(_, end)| end <= pos) {
                    next += 1;
                }
                let end = pos + needle.len();
                match reserved.get(next) {
                    // Every start before `taken_end` overlaps this reservation.
                    Some(&(start, taken_end)) if start < end => pos = taken_end,
                    _ if &input[pos..end] == needle => {
                        found.push((pos, end));
                        pos = end;
                    }
                    _ => pos += 1,
                }
            }
            if !found.is_empty() {
                // Two sorted, disjoint runs; the stable sort merges them.
                reserved.append(&mut found);
                reserved.sort();
            }
        }
        reserved
    }
}

/// Identifies a sensitive key independently of ASCII case, hyphens, and underscores.
///
/// The whole normalized name must match. Usage counters and token metadata such
/// as `max_tokens`, `token_count`, and `token_type` are therefore preserved, as
/// are pagination fields such as `next_page_token`.
#[must_use]
pub fn is_sensitive_key(key: &str) -> bool {
    let normalized: String = key
        .chars()
        .filter(|c| *c != '-' && *c != '_')
        .flat_map(char::to_lowercase)
        .collect();
    matches!(
        normalized.as_str(),
        "authorization"
            | "proxyauthorization"
            | "cookie"
            | "token"
            | "secret"
            | "password"
            | "apikey"
            | "privatekey"
            | "clientsecret"
            | "pairingcode"
            | "accesstoken"
            | "refreshtoken"
            | "idtoken"
            | "xapikey"
            | "setcookie"
            | "jwt"
            | "credentials"
            | "secretkey"
            | "passphrase"
            | "assertion"
    )
}

#[cfg(test)]
mod tests;
