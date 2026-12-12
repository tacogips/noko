use super::STDERR_TAIL_BYTES;
use noko_redact::Redactor;
use std::collections::VecDeque;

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
    bytes: VecDeque<u8>,
}
impl StderrTail {
    pub fn new() -> Self {
        Self::default()
    }
    pub fn push(&mut self, line: &[u8], redactor: &Redactor) {
        self.bytes.extend(redactor.redact_bytes(line));
        let excess = self.bytes.len().saturating_sub(STDERR_TAIL_BYTES);
        if excess > 0 {
            self.bytes.drain(..excess);
        }
    }
    pub fn as_string(&self) -> String {
        let (front, back) = self.bytes.as_slices();
        if back.is_empty() {
            return String::from_utf8_lossy(front).into_owned();
        }
        let mut joined = Vec::with_capacity(self.bytes.len());
        joined.extend_from_slice(front);
        joined.extend_from_slice(back);
        String::from_utf8_lossy(&joined).into_owned()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stderr_tail_keeps_last_cap_bytes() {
        let redactor = Redactor::new();
        let mut tail = StderrTail::new();
        assert_eq!(tail.as_string(), "");
        for i in 0..1000 {
            tail.push(format!("line-{i}\n").as_bytes(), &redactor);
        }
        let text = tail.as_string();
        assert_eq!(text.len(), STDERR_TAIL_BYTES);
        assert!(text.ends_with("line-999\n"));
        let mut expected = String::new();
        for i in 0..1000 {
            expected.push_str(&format!("line-{i}\n"));
        }
        assert_eq!(text, expected[expected.len() - STDERR_TAIL_BYTES..]);
    }

    #[test]
    fn stderr_tail_single_oversized_line() {
        let redactor = Redactor::new();
        let mut tail = StderrTail::new();
        let line = vec![b'a'; STDERR_TAIL_BYTES + 10];
        tail.push(&line, &redactor);
        assert_eq!(tail.as_string().len(), STDERR_TAIL_BYTES);
    }
}
