use std::collections::HashMap;

use noko_plugin_anydoc_core::ErrorKind;

pub(crate) type CMap = HashMap<Vec<u8>, String>;

fn hex(input: &[u8]) -> Option<Vec<u8>> {
    let digits = input.strip_prefix(b"<")?.strip_suffix(b">")?;
    if digits.is_empty() || !digits.len().is_multiple_of(2) {
        return None;
    }
    digits
        .as_chunks::<2>()
        .0
        .iter()
        .map(|pair| {
            let hi = (pair[0] as char).to_digit(16)?;
            let lo = (pair[1] as char).to_digit(16)?;
            Some((hi * 16 + lo) as u8)
        })
        .collect()
}

fn unicode(bytes: &[u8]) -> Option<String> {
    if !bytes.len().is_multiple_of(2) {
        return None;
    }
    let words: Vec<u16> = bytes
        .as_chunks::<2>()
        .0
        .iter()
        .map(|b| u16::from_be_bytes([b[0], b[1]]))
        .collect();
    String::from_utf16(&words).ok()
}

/// Read bfchar mappings as byte sequences, preserving UTF-16 surrogate pairs.
pub(crate) fn parse(content: &[u8]) -> Result<CMap, ErrorKind> {
    let mut map = CMap::new();
    let mut rest = content;
    while let Some(begin) = rest.windows(11).position(|v| v == b"beginbfchar") {
        rest = &rest[begin + 11..];
        let end = rest
            .windows(9)
            .position(|v| v == b"endbfchar")
            .ok_or(ErrorKind::Malformed)?;
        let fields: Vec<_> = rest[..end]
            .split(|b| b.is_ascii_whitespace())
            .filter(|v| !v.is_empty())
            .collect();
        if !fields.len().is_multiple_of(2) {
            return Err(ErrorKind::Malformed);
        }
        for pair in fields.as_chunks::<2>().0 {
            let source = hex(pair[0]).ok_or(ErrorKind::Malformed)?;
            let dest =
                unicode(&hex(pair[1]).ok_or(ErrorKind::Malformed)?).ok_or(ErrorKind::Malformed)?;
            if source.len() > 4 {
                return Err(ErrorKind::Malformed);
            }
            map.insert(source, dest);
        }
        rest = &rest[end + 9..];
    }
    let mut rest = content;
    while let Some(begin) = rest.windows(12).position(|v| v == b"beginbfrange") {
        rest = &rest[begin + 12..];
        let end = rest
            .windows(10)
            .position(|v| v == b"endbfrange")
            .ok_or(ErrorKind::Malformed)?;
        let data = &rest[..end];
        let mut tokens = Vec::new();
        let mut i = 0;
        while i < data.len() {
            if data[i].is_ascii_whitespace() {
                i += 1;
                continue;
            }
            if matches!(data[i], b'[' | b']') {
                tokens.push(&data[i..i + 1]);
                i += 1;
                continue;
            }
            if data[i] != b'<' {
                return Err(ErrorKind::Malformed);
            }
            let close = data[i..]
                .iter()
                .position(|b| *b == b'>')
                .ok_or(ErrorKind::Malformed)?
                + i;
            tokens.push(&data[i..=close]);
            i = close + 1;
        }
        let mut i = 0;
        while i < tokens.len() {
            let first = hex(tokens[i]).ok_or(ErrorKind::Malformed)?;
            let last =
                hex(tokens.get(i + 1).ok_or(ErrorKind::Malformed)?).ok_or(ErrorKind::Malformed)?;
            if first.is_empty() || first.len() > 4 || first.len() != last.len() {
                return Err(ErrorKind::Malformed);
            }
            let number = |bytes: &[u8]| bytes.iter().fold(0u32, |n, b| (n << 8) | u32::from(*b));
            let start = number(&first);
            let finish = number(&last);
            let count = finish
                .checked_sub(start)
                .and_then(|v| v.checked_add(1))
                .filter(|v| *v <= 65536)
                .ok_or(ErrorKind::Malformed)?;
            i += 2;
            let array = tokens.get(i) == Some(&b"[".as_slice());
            if array {
                i += 1;
            }
            let mut sequential = if array {
                Vec::new()
            } else {
                hex(tokens.get(i).ok_or(ErrorKind::Malformed)?).ok_or(ErrorKind::Malformed)?
            };
            for offset in 0..count {
                let code = (start + offset).to_be_bytes();
                let dest = if array {
                    let value = hex(tokens.get(i).ok_or(ErrorKind::Malformed)?)
                        .ok_or(ErrorKind::Malformed)?;
                    i += 1;
                    value
                } else {
                    let value = sequential.clone();
                    for byte in sequential.iter_mut().rev() {
                        let (next, carry) = byte.overflowing_add(1);
                        *byte = next;
                        if !carry {
                            break;
                        }
                    }
                    value
                };
                map.insert(
                    code[4 - first.len()..].to_vec(),
                    unicode(&dest).ok_or(ErrorKind::Malformed)?,
                );
                if map.len() > 65536 {
                    return Err(ErrorKind::Malformed);
                }
            }
            if array {
                if tokens.get(i) != Some(&b"]".as_slice()) {
                    return Err(ErrorKind::Malformed);
                }
                i += 1;
            } else {
                i += 1;
            }
        }
        rest = &rest[end + 10..];
    }
    Ok(map)
}

pub(crate) fn decode(input: &[u8], map: Option<&CMap>) -> String {
    let Some(map) = map else {
        return String::from_utf8_lossy(input).into_owned();
    };
    let mut result = String::new();
    let mut pos = 0;
    while pos < input.len() {
        let found = (1..=4.min(input.len() - pos))
            .rev()
            .find_map(|len| map.get(&input[pos..pos + len]).map(|s| (len, s)));
        if let Some((len, value)) = found {
            result.push_str(value);
            pos += len;
        } else {
            result.push(char::from(input[pos]));
            pos += 1;
        }
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn decodes_multibyte_and_utf16_surrogate_pairs() {
        let map = parse(b"2 beginbfchar <0001> <D83DDE00> <02> <00660069> endbfchar").unwrap();
        assert_eq!(decode(&[0, 1, 2], Some(&map)), "😀fi");
    }
    #[test]
    fn maps_ranges_and_explicit_arrays() {
        let map =
            parse(b"2 beginbfrange <01> <03> <0041> <04> <05> [<0066> <0069>] endbfrange").unwrap();
        assert_eq!(decode(&[1, 2, 3, 4, 5], Some(&map)), "ABCfi");
    }
    #[test]
    fn rejects_odd_length_mapping_codes() {
        assert_eq!(
            parse(b"1 beginbfchar <0> <0041> endbfchar"),
            Err(ErrorKind::Malformed)
        );
    }
}
