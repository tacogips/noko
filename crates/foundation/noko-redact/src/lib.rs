//! Secret redaction for text, bytes, and structured JSON.

mod json;
mod response;
mod stream;

pub use response::RedactionFailure;
pub use stream::StreamingRedactor;

use std::fmt;

/// Replacement for secret values.
pub const REDACTED_MARKER: &str = "[REDACTED]";
/// Default minimum length of a registered secret, in bytes.
pub const DEFAULT_MIN_SECRET_LEN: usize = 4;

/// Registered secrets used to scrub potentially sensitive output.
#[derive(Clone)]
pub struct Redactor {
    secrets: Vec<String>,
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
        let secret = secret.into();
        if secret.len() < self.min_secret_len
            || secret.trim().is_empty()
            || self.secrets.contains(&secret)
        {
            return;
        }
        self.secrets.push(secret);
        self.secrets.sort_by_key(|s| std::cmp::Reverse(s.len()));
    }

    /// Registers explicitly supplied environment values without reading the environment.
    pub fn register_env_values(&mut self, values: impl IntoIterator<Item = String>) {
        for value in values {
            self.register_secret(value);
        }
    }

    /// Registers an explicitly supplied credential, including whitespace-only values.
    /// Empty credentials are ignored because they occur at every position.
    pub fn register_exact_secret(&mut self, secret: impl Into<String>) {
        let secret = secret.into();
        if !secret.is_empty() && !self.secrets.contains(&secret) {
            self.secrets.push(secret);
            self.secrets.sort_by_key(|s| std::cmp::Reverse(s.len()));
        }
    }

    /// Adds registered secrets from another redactor, retaining this minimum length.
    pub fn include_secrets_from(&mut self, other: &Self) {
        self.register_env_values(other.secrets.iter().cloned());
    }

    /// Replaces registered secrets in valid UTF-8 text.
    #[must_use]
    pub fn redact_str(&self, input: &str) -> String {
        // Matching a valid UTF-8 secret in valid UTF-8 input preserves character boundaries.
        String::from_utf8_lossy(&self.redact_bytes(input.as_bytes())).into_owned()
    }

    /// Replaces registered secrets in arbitrary bytes without decoding the input.
    #[must_use]
    pub fn redact_bytes(&self, input: &[u8]) -> Vec<u8> {
        // Reserve matches in descending secret length before emitting replacements.
        // This prevents an earlier-starting short match from splitting a longer one.
        let mut buffers: Option<(Vec<bool>, Vec<usize>)> = None;
        for secret in &self.secrets {
            let bytes = secret.as_bytes();
            for (start, window) in input.windows(bytes.len()).enumerate() {
                let end = start + bytes.len();
                if window == bytes {
                    let (occupied, matches) = buffers
                        .get_or_insert_with(|| (vec![false; input.len()], vec![0; input.len()]));
                    if !occupied[start..end].iter().any(|taken| *taken) {
                        occupied[start..end].fill(true);
                        matches[start] = bytes.len();
                    }
                }
            }
        }
        let Some((_, matches)) = buffers else {
            return input.to_vec();
        };
        let mut output = Vec::with_capacity(input.len());
        let mut pos = 0;
        while pos < input.len() {
            if matches[pos] != 0 {
                output.extend_from_slice(REDACTED_MARKER.as_bytes());
                pos += matches[pos];
            } else {
                output.push(input[pos]);
                pos += 1;
            }
        }
        output
    }
}

/// Identifies a sensitive key independently of ASCII case, hyphens, and underscores.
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
    )
}

#[cfg(test)]
mod allocation_tests {
    use super::*;

    fn original(redactor: &Redactor, input: &[u8]) -> Vec<u8> {
        let mut occupied = vec![false; input.len()];
        let mut matches = vec![0; input.len()];
        for secret in &redactor.secrets {
            let bytes = secret.as_bytes();
            for (start, window) in input.windows(bytes.len()).enumerate() {
                let end = start + bytes.len();
                if window == bytes && !occupied[start..end].iter().any(|taken| *taken) {
                    occupied[start..end].fill(true);
                    matches[start] = bytes.len();
                }
            }
        }
        let mut output = Vec::with_capacity(input.len());
        let mut pos = 0;
        while pos < input.len() {
            if matches[pos] != 0 {
                output.extend_from_slice(REDACTED_MARKER.as_bytes());
                pos += matches[pos];
            } else {
                output.push(input[pos]);
                pos += 1;
            }
        }
        output
    }

    #[test]
    fn deferred_allocations_match_original_algorithm() {
        for (secrets, input) in [
            (vec![], b"nothing".as_slice()),
            (vec!["abc"], b"nothing".as_slice()),
            (vec!["abc", "bcd"], b"abcd".as_slice()),
            (vec!["bcd", "abc"], b"abcd".as_slice()),
            (vec!["ab", "abc", "xy"], b"abcabxyabc".as_slice()),
            (vec!["ab"], b"\xffab\xfeabab".as_slice()),
        ] {
            let mut redactor = Redactor::with_min_secret_len(1);
            for secret in secrets {
                redactor.register_exact_secret(secret);
            }
            assert_eq!(redactor.redact_bytes(input), original(&redactor, input));
        }
    }
}
