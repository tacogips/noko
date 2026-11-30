//! Bound grammar work before the recursive parser receives a document.

use super::GraphqlError;

pub(super) const MAX_NESTING: usize = 64;
pub(super) const MAX_SELECTION_WORK: usize = 65_536;
const MAX_GRAMMAR_BYTES: usize = 65_536;
const UTF8_BOM: &[u8] = "\u{feff}".as_bytes();

/// This scan only bounds structural work. The parser owns syntax validation.
pub(super) fn lexical_budget(mut input: &[u8]) -> Result<(), GraphqlError> {
    let mut stack = Vec::new();
    let mut grammar_bytes = 0;
    while let Some((&byte, remaining)) = input.split_first() {
        input = remaining;
        match byte {
            b' ' | b'\t' | b'\n' | b'\r' | b',' => continue,
            b'#' => {
                let line = input
                    .iter()
                    .position(|byte| matches!(byte, b'\n' | b'\r'))
                    .unwrap_or(input.len());
                input = &input[line..];
                continue;
            }
            b'\xef' if remaining.starts_with(&UTF8_BOM[1..]) => {
                input = &remaining[2..];
                continue;
            }
            b'"' if input.starts_with(b"\"\"") => input = string_end(&input[2..], true)?,
            b'"' => input = string_end(input, false)?,
            b'{' | b'[' | b'(' => {
                stack.push(match byte {
                    b'{' => b'}',
                    b'[' => b']',
                    _ => b')',
                });
                if stack.len() > MAX_NESTING {
                    return Err(GraphqlError::DocumentTooComplex);
                }
            }
            b'}' | b']' | b')' if stack.pop() != Some(byte) => {
                return Err(GraphqlError::InvalidDocument);
            }
            _ => {}
        }
        // Charge all significant source bytes. The parser can tokenize adjacent
        // literals as multiple nodes even within one uninterrupted run.
        grammar_bytes += 1;
        if grammar_bytes > MAX_GRAMMAR_BYTES {
            return Err(GraphqlError::DocumentTooComplex);
        }
    }
    if !stack.is_empty() {
        return Err(GraphqlError::InvalidDocument);
    }
    Ok(())
}

fn string_end(mut input: &[u8], block: bool) -> Result<&[u8], GraphqlError> {
    while let Some((&byte, remaining)) = input.split_first() {
        input = remaining;
        if block {
            if byte == b'\\' && input.starts_with(b"\"\"\"") {
                input = &input[3..];
            } else if byte == b'"' && input.starts_with(b"\"\"") {
                return Ok(&input[2..]);
            }
        } else {
            match byte {
                b'"' => return Ok(input),
                b'\\' if !input.is_empty() => input = &input[1..],
                b'\n' | b'\r' => return Err(GraphqlError::InvalidDocument),
                _ => {}
            }
        }
    }
    Err(GraphqlError::InvalidDocument)
}
