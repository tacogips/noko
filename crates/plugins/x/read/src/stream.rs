//! Incremental framing for the provider's newline-delimited event stream.

/// Splits events at byte-level LF delimiters without waiting for end of stream.
#[derive(Debug, Default)]
pub struct EventFramer {
    pending: Vec<u8>,
}

impl EventFramer {
    /// Returns complete event payloads from this chunk, retaining a partial frame.
    /// Empty lines are keep-alives and are not returned as events.
    pub fn push(&mut self, chunk: &[u8]) -> Vec<Vec<u8>> {
        let mut events = Vec::new();
        for &byte in chunk {
            if byte == b'\n' {
                if self.pending.last() == Some(&b'\r') {
                    self.pending.pop();
                }
                if !self.pending.is_empty() {
                    events.push(std::mem::take(&mut self.pending));
                }
            } else {
                self.pending.push(byte);
            }
        }
        events
    }
}

#[cfg(test)]
mod tests {
    use super::EventFramer;

    #[test]
    fn emits_crlf_and_lf_frames_incrementally() {
        let mut framer = EventFramer::default();
        assert!(framer.push(b"{\"a\":1}\r").is_empty());
        assert_eq!(
            framer.push(b"\n{\"b\":2}\npartial"),
            [b"{\"a\":1}".to_vec(), b"{\"b\":2}".to_vec()]
        );
        assert_eq!(framer.push(b"-end\n"), [b"partial-end".to_vec()]);
    }

    #[test]
    fn handles_split_utf8_and_keepalives_as_bytes() {
        let mut framer = EventFramer::default();
        assert!(framer.push(&[0xe3, 0x81]).is_empty());
        assert_eq!(
            framer.push(&[0x82, b'\n', b'\r', b'\n']),
            [vec![0xe3, 0x81, 0x82]]
        );
    }
}
