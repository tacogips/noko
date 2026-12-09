use crate::{REDACTED_MARKER, Redactor, secret::wipe_string};

/// Shortest partial secret, in bytes, that is masked at end of stream.
const MIN_MASKED_PREFIX_LEN: usize = 2;

/// Incrementally redacts one logical UTF-8 stream.
///
/// Unlike whole-value redaction, overlapping matches are merged, even when a
/// shorter match starts first. This may redact extra text but never reveals an
/// overlap. Pending text is bounded by the longest registered secret.
pub struct StreamingRedactor {
    redactor: Redactor,
    pending: String,
    masked: Vec<bool>,
    in_mask: bool,
    max_len: usize,
}

impl Drop for StreamingRedactor {
    fn drop(&mut self) {
        // The retained suffix may hold part of a secret.
        wipe_string(&mut self.pending);
    }
}

impl StreamingRedactor {
    pub(crate) fn new(redactor: Redactor) -> Self {
        let max_len = redactor
            .secrets
            .iter()
            .map(|secret| secret.as_str().len())
            .max()
            .unwrap_or(0);
        Self {
            redactor,
            pending: String::new(),
            masked: Vec::new(),
            in_mask: false,
            max_len,
        }
    }

    /// Redacts a chunk, retaining any suffix that could start a later match.
    #[must_use]
    pub fn push(&mut self, chunk: &str) -> String {
        self.pending.push_str(chunk);
        self.masked.resize(self.pending.len(), false);
        self.mark_matches();
        let mut end = self
            .pending
            .len()
            .saturating_sub(self.max_len.saturating_sub(1));
        while !self.pending.is_char_boundary(end) {
            end -= 1;
        }
        self.emit(end)
    }

    /// Finishes a stream at a clean end of input.
    ///
    /// A final suffix of two or more bytes that begins a registered secret is
    /// masked. A single trailing byte is not: masking it would corrupt ordinary
    /// output and reveal the first byte of a secret. Bytes that belong to a
    /// complete match stay masked.
    #[must_use]
    pub fn finish(mut self) -> String {
        for secret in &self.redactor.secrets {
            let secret = secret.as_str();
            let max = self.pending.len().min(secret.len().saturating_sub(1));
            for len in MIN_MASKED_PREFIX_LEN..=max {
                let start = self.pending.len() - len;
                if self.pending.as_bytes()[start..] == secret.as_bytes()[..len] {
                    self.masked[start..].fill(true);
                }
            }
        }
        self.emit(self.pending.len())
    }

    /// Discards the uncommitted suffix when delivery is cancelled.
    pub fn cancel(self) {}

    fn mark_matches(&mut self) {
        for secret in &self.redactor.secrets {
            let bytes = secret.as_str().as_bytes();
            for (start, window) in self.pending.as_bytes().windows(bytes.len()).enumerate() {
                if window == bytes {
                    self.masked[start..start + bytes.len()].fill(true);
                }
            }
        }
    }

    fn emit(&mut self, end: usize) -> String {
        let mut output = Vec::new();
        for (index, byte) in self.pending.as_bytes()[..end].iter().enumerate() {
            if self.masked[index] {
                if !self.in_mask {
                    output.extend_from_slice(REDACTED_MARKER.as_bytes());
                    self.in_mask = true;
                }
            } else {
                output.push(*byte);
                self.in_mask = false;
            }
        }
        self.pending.drain(..end);
        self.masked.drain(..end);
        // Valid UTF-8 input and matches ensure emitted boundaries stay valid.
        String::from_utf8_lossy(&output).into_owned()
    }
}
