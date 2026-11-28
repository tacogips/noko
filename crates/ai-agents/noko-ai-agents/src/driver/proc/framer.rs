use super::STDERR_TAIL_BYTES;
use noko_redact::Redactor;

/// Frames byte records without buffering beyond the configured line limit.
pub struct BoundedLineFramer {
    pending: Vec<u8>,
    max: usize,
}
impl BoundedLineFramer {
    pub fn new(max_line_bytes: usize) -> Self {
        Self {
            pending: Vec::new(),
            max: max_line_bytes,
        }
    }
    pub fn push_chunk(&mut self, mut chunk: &[u8]) -> Result<Vec<Vec<u8>>, usize> {
        let mut lines = Vec::new();
        while !chunk.is_empty() {
            let end = chunk.iter().position(|b| *b == b'\n');
            let len = end.unwrap_or(chunk.len());
            if len > self.max.saturating_sub(self.pending.len()) {
                return Err(self.max);
            }
            self.pending.extend_from_slice(&chunk[..len]);
            if end.is_some() {
                lines.push(std::mem::take(&mut self.pending));
                chunk = &chunk[len + 1..];
            } else {
                break;
            }
        }
        Ok(lines)
    }
    pub fn finish(&mut self) -> Result<Option<Vec<u8>>, usize> {
        Ok((!self.pending.is_empty()).then(|| std::mem::take(&mut self.pending)))
    }
}

/// Retains the last redacted stderr bytes.
#[derive(Default)]
pub struct StderrTail {
    bytes: Vec<u8>,
}
impl StderrTail {
    pub fn new() -> Self {
        Self::default()
    }
    pub fn push(&mut self, line: &[u8], redactor: &Redactor) {
        self.bytes.extend(redactor.redact_bytes(line));
        if self.bytes.len() > STDERR_TAIL_BYTES {
            self.bytes.drain(..self.bytes.len() - STDERR_TAIL_BYTES);
        }
    }
    pub fn as_string(&self) -> String {
        String::from_utf8_lossy(&self.bytes).into_owned()
    }
}
