use crate::{
    deflate::inflate,
    pdf_cmap::{self, CMap},
};
use noko_plugin_anydoc_core::ErrorKind;
use std::collections::HashMap;

const MAX_STREAM: usize = 32_000_000;

pub(crate) fn extract(bytes: &[u8]) -> Result<String, ErrorKind> {
    let mut offset = 0;
    let mut streams: Vec<(Option<String>, Vec<u8>)> = Vec::new();
    while let Some(relative) = bytes[offset..].windows(6).position(|v| v == b"stream") {
        let marker = offset + relative;
        let dict_start = dictionary_start(&bytes[..marker]).ok_or(ErrorKind::Malformed)?;
        let dict = &bytes[dict_start..marker];
        let mut start = marker + 6;
        if bytes.get(start..start + 2) == Some(b"\r\n") {
            start += 2;
        } else if bytes.get(start) == Some(&b'\n') {
            start += 1;
        } else {
            return Err(ErrorKind::Malformed);
        }
        let end = start
            + bytes[start..]
                .windows(9)
                .position(|v| v == b"endstream")
                .ok_or(ErrorKind::Malformed)?;
        let mut content = &bytes[start..end];
        if content.ends_with(b"\r\n") {
            content = &content[..content.len() - 2];
        } else if content.ends_with(b"\n") {
            content = &content[..content.len() - 1];
        }
        if non_content_stream(dict) {
            offset = end + 9;
            continue;
        }
        let filter = dict.windows(7).position(|v| v == b"/Filter");
        let flate = filter.is_some_and(|pos| {
            let value = &dict[pos + 7..];
            let value = value.trim_ascii_start();
            value.starts_with(b"/FlateDecode") || value.starts_with(b"[/FlateDecode]")
        });
        if flate {
            if content.len() < 6
                || content[0] & 15 != 8
                || !u16::from_be_bytes([content[0], content[1]]).is_multiple_of(31)
                || content[1] & 0x20 != 0
            {
                return Err(ErrorKind::Malformed);
            }
            let decoded = inflate(&content[2..content.len() - 4], MAX_STREAM)?;
            let (mut a, mut b) = (1u32, 0u32);
            for byte in &decoded {
                a = (a + u32::from(*byte)) % 65521;
                b = (b + a) % 65521;
            }
            let checksum = u32::from_be_bytes(
                content[content.len() - 4..]
                    .try_into()
                    .map_err(|_| ErrorKind::Malformed)?,
            );
            if checksum != (b << 16) | a {
                return Err(ErrorKind::Malformed);
            }
            streams.push((object_id(&bytes[..dict_start]), decoded));
        } else if filter.is_none() {
            streams.push((object_id(&bytes[..dict_start]), content.to_vec()));
        }
        offset = end + 9;
    }
    let mut maps = HashMap::new();
    let mut standalone = Vec::new();
    for (id, stream) in &streams {
        let map = pdf_cmap::parse(stream)?;
        if !map.is_empty() {
            if let Some(id) = id {
                maps.insert(id.clone(), map.clone());
            }
            standalone.push(map);
        }
    }
    let fonts = font_maps(bytes, &maps);
    let fallback = (standalone.len() == 1 && fonts.is_empty()).then(|| &standalone[0]);
    let mut output = Vec::new();
    for (_, stream) in &streams {
        let end_char = stream
            .windows(9)
            .rposition(|v| v == b"endbfchar")
            .map(|pos| pos + 9);
        let end_range = stream
            .windows(10)
            .rposition(|v| v == b"endbfrange")
            .map(|pos| pos + 10);
        let end = end_char.into_iter().chain(end_range).max().unwrap_or(0);
        let body = &stream[end..];
        let value = text_with_maps(body, &fonts, fallback)?;
        if !value.is_empty() {
            output.push(value);
        }
    }
    Ok(output.join("\n"))
}

fn object_id(prefix: &[u8]) -> Option<String> {
    let words: Vec<_> = prefix
        .split(|b| b.is_ascii_whitespace())
        .filter(|v| !v.is_empty())
        .collect();
    let at = words.iter().rposition(|word| *word == b"obj")?;
    if at < 2 || words[at - 1] != b"0" {
        return None;
    }
    let id = std::str::from_utf8(words[at - 2]).ok()?;
    id.parse::<u64>().ok()?;
    Some(id.to_owned())
}

// Resolve indirect ToUnicode references and resource names. Ambiguous resource
// aliases are omitted rather than applying a different page's font mapping.
fn font_maps(bytes: &[u8], maps: &HashMap<String, CMap>) -> HashMap<String, CMap> {
    let tokens: Vec<_> = bytes
        .split(|b| b.is_ascii_whitespace() || matches!(b, b'<' | b'>' | b'[' | b']'))
        .filter(|v| !v.is_empty())
        .collect();
    let mut font_refs = HashMap::new();
    let mut i = 0;
    while i + 3 < tokens.len() {
        if tokens[i + 1] == b"0" && tokens[i + 2] == b"obj" {
            let start = i + 3;
            let end = (start..tokens.len())
                .find(|&n| tokens[n] == b"endobj")
                .unwrap_or(tokens.len());
            if let Some(at) = (start..end).find(|&n| tokens[n] == b"/ToUnicode")
                && at + 3 < end
                && tokens[at + 2] == b"0"
                && tokens[at + 3] == b"R"
                && let (Ok(font), Ok(cmap)) = (
                    std::str::from_utf8(tokens[i]),
                    std::str::from_utf8(tokens[at + 1]),
                )
                && maps.contains_key(cmap)
            {
                font_refs.insert(font.to_owned(), cmap.to_owned());
            }
            i = end;
        }
        i += 1;
    }
    let mut aliases: HashMap<String, Option<String>> = HashMap::new();
    for window in tokens.windows(4) {
        if window[0].starts_with(b"/")
            && window[2] == b"0"
            && window[3] == b"R"
            && let (Ok(name), Ok(font)) = (
                std::str::from_utf8(&window[0][1..]),
                std::str::from_utf8(window[1]),
            )
            && let Some(cmap) = font_refs.get(font)
        {
            aliases
                .entry(name.to_owned())
                .and_modify(|old| {
                    if old.as_ref() != Some(cmap) {
                        *old = None;
                    }
                })
                .or_insert_with(|| Some(cmap.clone()));
        }
    }
    aliases
        .into_iter()
        .filter_map(|(name, reference)| {
            reference.and_then(|id| maps.get(&id).cloned().map(|map| (name, map)))
        })
        .collect()
}

// Binary resource streams can contain arbitrary parentheses and must not be
// interpreted as page text, even when they use the same compression filter.
fn non_content_stream(dict: &[u8]) -> bool {
    let names: Vec<&[u8]> = dict
        .split(|byte| {
            byte.is_ascii_whitespace()
                || matches!(byte, b'<' | b'>' | b'[' | b']' | b'(' | b')' | b'/')
        })
        .filter(|name| !name.is_empty())
        .collect();
    names.iter().any(|name| {
        matches!(*name, b"Length1" | b"Length2" | b"Length3") || name.starts_with(b"FontFile")
    }) || names.windows(2).any(|pair| {
        matches!(
            pair,
            [b"Type", b"XObject" | b"XRef" | b"ObjStm" | b"Metadata"]
        ) || matches!(pair, [b"Subtype", b"Image"])
    })
}

fn dictionary_start(bytes: &[u8]) -> Option<usize> {
    let mut depth = 0usize;
    let mut i = bytes.len();
    while i >= 2 {
        if &bytes[i - 2..i] == b">>" {
            depth += 1;
            i -= 2;
        } else if &bytes[i - 2..i] == b"<<" {
            depth = depth.checked_sub(1)?;
            if depth == 0 {
                return Some(i - 2);
            }
            i -= 2;
        } else {
            i -= 1;
        }
    }
    None
}

pub(crate) fn text(bytes: &[u8]) -> Result<String, ErrorKind> {
    text_with_maps(bytes, &HashMap::new(), None)
}

fn text_with_maps(
    bytes: &[u8],
    maps: &HashMap<String, CMap>,
    fallback: Option<&CMap>,
) -> Result<String, ErrorKind> {
    let mut current = fallback;
    let mut output = String::new();
    let mut i = 0;
    let mut in_array = false;
    let mut array_has_text = false;
    while i < bytes.len() {
        if bytes[i] == b'/' {
            let start = i + 1;
            let end = (start..bytes.len())
                .find(|&j| bytes[j].is_ascii_whitespace() || b"/[]<>()".contains(&bytes[j]))
                .unwrap_or(bytes.len());
            let following = bytes[end..]
                .split(|b| b.is_ascii_whitespace())
                .filter(|v| !v.is_empty());
            let mut tokens = following;
            if tokens.next().is_some_and(|size| {
                std::str::from_utf8(size)
                    .ok()
                    .and_then(|v| v.parse::<f64>().ok())
                    .is_some()
            }) && tokens.next() == Some(b"Tf".as_slice())
            {
                current = std::str::from_utf8(&bytes[start..end])
                    .ok()
                    .and_then(|name| maps.get(name));
            }
            i = end;
        } else if bytes[i] == b'[' {
            in_array = true;
            array_has_text = false;
            i += 1;
        } else if bytes[i] == b']' {
            in_array = false;
            i += 1;
        } else if bytes[i] == b'(' {
            i += 1;
            let mut buf = Vec::new();
            let mut closed = false;
            while i < bytes.len() {
                let b = bytes[i];
                i += 1;
                if b == b')' {
                    closed = true;
                    break;
                }
                if b == b'\\' && i < bytes.len() {
                    let escaped = bytes[i];
                    i += 1;
                    match escaped {
                        b'n' => buf.push(b'\n'),
                        b'r' => buf.push(b'\r'),
                        b't' => buf.push(b'\t'),
                        b'b' => buf.push(8),
                        b'f' => buf.push(12),
                        b'0'..=b'7' => {
                            let mut value = u16::from(escaped - b'0');
                            for _ in 0..2 {
                                if i < bytes.len() && matches!(bytes[i], b'0'..=b'7') {
                                    value = value * 8 + u16::from(bytes[i] - b'0');
                                    i += 1;
                                } else {
                                    break;
                                }
                            }
                            buf.push(value as u8);
                        }
                        b'\n' => (),
                        b'\r' => {
                            if bytes.get(i) == Some(&b'\n') {
                                i += 1;
                            }
                        }
                        _ => buf.push(escaped),
                    }
                } else {
                    buf.push(b);
                }
            }
            if !closed {
                return Err(ErrorKind::Malformed);
            }
            if !output.is_empty() && !(in_array && array_has_text) {
                output.push(' ');
            }
            output.push_str(&pdf_cmap::decode(&buf, current));
            array_has_text = in_array;
        } else if bytes[i] == b'<' && bytes.get(i + 1) != Some(&b'<') {
            let Some(end) = bytes[i + 1..].iter().position(|b| *b == b'>') else {
                return Err(ErrorKind::Malformed);
            };
            let digits: Vec<_> = bytes[i + 1..i + 1 + end]
                .iter()
                .copied()
                .filter(|b| !b.is_ascii_whitespace())
                .collect();
            let mut buf = Vec::new();
            for pair in digits.chunks(2) {
                let digit = |b: u8| (b as char).to_digit(16).ok_or(ErrorKind::Malformed);
                let hi = digit(pair[0])?;
                let lo = pair.get(1).map_or(Ok(0), |b| digit(*b))?;
                buf.push((hi * 16 + lo) as u8);
            }
            if !output.is_empty() && !(in_array && array_has_text) {
                output.push(' ');
            }
            output.push_str(&pdf_cmap::decode(&buf, current));
            array_has_text = in_array;
            i += end + 2;
        } else {
            i += 1;
        }
    }
    Ok(output)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn separate_fonts_select_their_own_unicode_maps() {
        let pdf = b"1 0 obj << /Type /Font /ToUnicode 3 0 R >> endobj\n\
                    2 0 obj << /Type /Font /ToUnicode 4 0 R >> endobj\n\
                    3 0 obj << >> stream\n1 beginbfchar <0001> <D83DDE00> endbfchar\nendstream endobj\n\
                    4 0 obj << >> stream\n1 beginbfchar <0001> <00660069> endbfchar\nendstream endobj\n\
                    5 0 obj << /Font << /F1 1 0 R /F2 2 0 R >> >> endobj\n\
                    6 0 obj << >> stream\n/F1 12 Tf <0001> Tj /F2 12 Tf <0001> Tj\nendstream endobj";
        assert_eq!(extract(pdf).as_deref(), Ok("😀 fi"));
    }
}
