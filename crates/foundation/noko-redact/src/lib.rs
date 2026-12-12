//! Secret redaction for text, bytes, and structured JSON.

mod json;
mod response;
mod secret;
mod stream;

pub use response::RedactionFailure;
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
        self.sort_secrets();
    }

    /// Orders secrets by descending length; the stable sort keeps insertion order for ties.
    fn sort_secrets(&mut self) {
        self.secrets
            .sort_by_key(|s| std::cmp::Reverse(s.as_str().len()));
    }

    /// Registers explicitly supplied environment values without reading the environment.
    pub fn register_env_values(&mut self, values: impl IntoIterator<Item = String>) {
        // One stable sort at the end orders ties exactly as per-insert sorting did.
        for value in values {
            let secret = Secret::new(value);
            let text = secret.as_str();
            if text.len() < self.min_secret_len
                || text.trim().is_empty()
                || self.secrets.iter().any(|known| known.as_str() == text)
            {
                continue;
            }
            self.secrets.push(secret);
        }
        self.sort_secrets();
    }

    /// Registers an explicitly supplied credential, including whitespace-only values.
    /// Empty credentials are ignored because they occur at every position.
    pub fn register_exact_secret(&mut self, secret: impl Into<String>) {
        // Wrapped before the checks so that rejected values are wiped too.
        let secret = Secret::new(secret.into());
        let value = secret.as_str();
        if !value.is_empty() && !self.secrets.iter().any(|known| known.as_str() == value) {
            self.secrets.push(secret);
            self.sort_secrets();
        }
    }

    /// Adds registered secrets from another redactor, retaining this minimum length.
    pub fn include_secrets_from(&mut self, other: &Self) {
        self.register_env_values(other.secrets.iter().map(|s| s.as_str().to_owned()));
    }

    /// Replaces registered secrets in valid UTF-8 text.
    #[must_use]
    pub fn redact_str(&self, input: &str) -> String {
        let matches = self.reserve_matches(input.as_bytes());
        if matches.is_empty() {
            return input.to_owned();
        }
        // Matching a valid UTF-8 secret in valid UTF-8 input preserves character boundaries.
        let output = Self::replace_ranges(input.as_bytes(), &matches);
        String::from_utf8(output)
            .unwrap_or_else(|error| String::from_utf8_lossy(error.as_bytes()).into_owned())
    }

    /// Replaces registered secrets in arbitrary bytes without decoding the input.
    ///
    /// Working memory beyond the output is proportional to the number of
    /// matches, not to the length of the input.
    #[must_use]
    pub fn redact_bytes(&self, input: &[u8]) -> Vec<u8> {
        Self::replace_ranges(input, &self.reserve_matches(input))
    }

    /// Copies `input`, replacing each ascending, disjoint range with the marker.
    fn replace_ranges(input: &[u8], matches: &[(usize, usize)]) -> Vec<u8> {
        let mut output = Vec::with_capacity(input.len());
        let mut pos = 0;
        for &(start, end) in matches {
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
            // Built per call, never stored: a finder keeps its own copy of the
            // needle, which would escape the zeroing done by `Secret`.
            let finder = memchr::memmem::Finder::new(needle);
            let (mut pos, mut next) = (0, 0);
            while pos + needle.len() <= input.len() {
                // Offsets before the next occurrence cannot match, so skip them.
                let Some(offset) = finder.find(&input[pos..]) else {
                    break;
                };
                pos += offset;
                while reserved.get(next).is_some_and(|&(_, end)| end <= pos) {
                    next += 1;
                }
                let end = pos + needle.len();
                match reserved.get(next) {
                    // Every start before `taken_end` overlaps this reservation.
                    Some(&(start, taken_end)) if start < end => pos = taken_end,
                    _ => {
                        found.push((pos, end));
                        pos = end;
                    }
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
    // Longest sensitive name is 18 bytes; no allocation for anything longer.
    let mut normalized = [0u8; 24];
    let mut len = 0;
    for c in key.chars().filter(|c| *c != '-' && *c != '_') {
        // Every sensitive name is ASCII. A non-ASCII char lowercases to non-ASCII
        // or, for U+212A KELVIN SIGN, to 'k' (kept for equivalence below).
        for lower in c.to_lowercase() {
            if !lower.is_ascii() || len == normalized.len() {
                return false;
            }
            normalized[len] = lower as u8;
            len += 1;
        }
    }
    matches!(
        &normalized[..len],
        b"authorization"
            | b"proxyauthorization"
            | b"cookie"
            | b"token"
            | b"secret"
            | b"password"
            | b"apikey"
            | b"privatekey"
            | b"clientsecret"
            | b"pairingcode"
            | b"accesstoken"
            | b"refreshtoken"
            | b"idtoken"
            | b"xapikey"
            | b"setcookie"
            | b"jwt"
            | b"credentials"
            | b"secretkey"
            | b"passphrase"
            | b"assertion"
    )
}

#[cfg(test)]
mod allocation_tests {
    use super::*;

    fn original(redactor: &Redactor, input: &[u8]) -> Vec<u8> {
        let mut occupied = vec![false; input.len()];
        let mut matches = vec![0; input.len()];
        for secret in &redactor.secrets {
            let bytes = secret.as_str().as_bytes();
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

#[cfg(test)]
mod tests;
