//! Bounded assembly of output lines for `on_line` callbacks.

/// Largest slice ever passed to `on_line`, including the newline.
///
/// A longer line is delivered once as its first `MAX_LINE_BYTES` bytes, without a
/// newline, and the rest of it up to and including its newline is skipped. The
/// skipped bytes are never presented as the start of another line.
pub const MAX_LINE_BYTES: usize = 1024 * 1024;

pub(crate) struct LineAssembler {
    pending: Vec<u8>,
    skipping: bool,
    max: usize,
}

impl Default for LineAssembler {
    fn default() -> Self {
        Self::with_max(MAX_LINE_BYTES)
    }
}

impl LineAssembler {
    /// An assembler whose lines are at most `max` bytes, itself clamped to
    /// `1..=MAX_LINE_BYTES`.
    pub(crate) fn with_max(max: usize) -> Self {
        Self {
            pending: Vec::new(),
            skipping: false,
            max: max.clamp(1, MAX_LINE_BYTES),
        }
    }

    pub(crate) fn push(&mut self, mut data: &[u8], mut emit: impl FnMut(&[u8])) {
        while !data.is_empty() {
            let newline = data.iter().position(|byte| *byte == b'\n');
            let (segment, rest) = data.split_at(newline.map_or(data.len(), |at| at + 1));
            data = rest;
            if !self.skipping {
                let room = self.max - self.pending.len();
                let overflow = segment.len() > room;
                self.pending
                    .extend_from_slice(&segment[..segment.len().min(room)]);
                if overflow || newline.is_some() {
                    emit(&self.pending);
                    self.pending.clear();
                    self.skipping = overflow;
                }
            }
            if newline.is_some() {
                self.skipping = false;
            }
        }
    }

    /// Deliver an unterminated final line.
    pub(crate) fn finish(&mut self, emit: impl FnOnce(&[u8])) {
        if !self.pending.is_empty() {
            emit(&self.pending);
            self.pending.clear();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn lengths(chunks: &[&[u8]]) -> Vec<(usize, bool)> {
        let mut assembler = LineAssembler::default();
        let mut seen = Vec::new();
        let mut record = |line: &[u8]| seen.push((line.len(), line.ends_with(b"\n")));
        for chunk in chunks {
            assembler.push(chunk, &mut record);
            assert!(assembler.pending.len() <= MAX_LINE_BYTES);
        }
        assembler.finish(record);
        seen
    }

    #[test]
    fn splits_lines_across_chunks() {
        assert_eq!(
            lengths(&[b"ab", b"c\nde\n", b"\nf"]),
            [(4, true), (3, true), (1, true), (1, false)]
        );
    }

    #[test]
    fn unterminated_oversized_line_is_delivered_once_and_bounded() {
        let chunk = vec![b'x'; MAX_LINE_BYTES / 2 + 1];
        assert_eq!(
            lengths(&[&chunk, &chunk, &chunk, &chunk]),
            [(MAX_LINE_BYTES, false)]
        );
        assert_eq!(
            lengths(&[&chunk, &chunk, &chunk, b"tail\nnext\n"]),
            [(MAX_LINE_BYTES, false), (5, true)]
        );
    }

    #[test]
    fn line_limit_includes_the_newline() {
        let mut exact = vec![b'x'; MAX_LINE_BYTES - 1];
        exact.push(b'\n');
        assert_eq!(lengths(&[&exact]), [(MAX_LINE_BYTES, true)]);
        let full = vec![b'x'; MAX_LINE_BYTES];
        assert_eq!(lengths(&[&full]), [(MAX_LINE_BYTES, false)]);
        assert_eq!(
            lengths(&[&full, b"\nok\n"]),
            [(MAX_LINE_BYTES, false), (3, true)]
        );
    }
}
