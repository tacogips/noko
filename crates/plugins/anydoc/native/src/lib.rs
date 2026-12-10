#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

mod archive;
mod deflate;
mod legacy;
mod pdf_cmap;
mod pdf_stream;
mod rtf;
mod spreadsheet;

use noko_plugin_anydoc_core::{Engine, ErrorKind, Format};

pub struct NativeEngine;
impl Engine for NativeEngine {
    fn convert(&self, input: &[u8], format: Format) -> Result<String, ErrorKind> {
        std::panic::catch_unwind(|| convert(input, format)).map_err(|_| ErrorKind::Panic)?
    }
}

fn convert(input: &[u8], format: Format) -> Result<String, ErrorKind> {
    match format {
        Format::Csv => csv(input),
        Format::Rtf => rtf::extract(input),
        Format::Pdf => pdf(input),
        Format::Doc | Format::Ppt => legacy::extract(input, format),
        Format::Excel if input.starts_with(&[0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1]) => {
            Err(ErrorKind::Unsupported)
        }
        Format::Docx
        | Format::Pptx
        | Format::Excel
        | Format::Odt
        | Format::Ods
        | Format::Odp
        | Format::Epub => {
            let parts = archive::extract(input, |name| match format {
                Format::Docx => name == "word/document.xml",
                Format::Pptx => name.starts_with("ppt/slides/slide") && name.ends_with(".xml"),
                Format::Excel => {
                    name == "xl/sharedStrings.xml"
                        || (name.starts_with("xl/worksheets/sheet") && name.ends_with(".xml"))
                }
                Format::Odt | Format::Ods | Format::Odp => name == "content.xml",
                Format::Epub => name.ends_with(".xhtml") || name.ends_with(".html"),
                _ => false,
            })?;
            if format == Format::Excel
                && parts
                    .iter()
                    .any(|(name, _)| name.starts_with("xl/worksheets/"))
            {
                return spreadsheet::extract(&parts);
            }
            let mut output = Vec::new();
            for (_, bytes) in parts {
                output.push(xml_text(&bytes)?);
            }
            Ok(output.join("\n\n"))
        }
    }
}

fn xml_text(bytes: &[u8]) -> Result<String, ErrorKind> {
    let text = std::str::from_utf8(bytes).map_err(|_| ErrorKind::Malformed)?;
    let mut output = String::new();
    let mut in_tag = false;
    let mut tag = String::new();
    for ch in text.chars() {
        if ch == '<' {
            if in_tag {
                return Err(ErrorKind::Malformed);
            }
            in_tag = true;
            tag.clear();
        } else if ch == '>' {
            if !in_tag {
                return Err(ErrorKind::Malformed);
            }
            in_tag = false;
            if matches!(tag.trim(), "/w:p" | "/text:p" | "/p" | "/a:p" | "/row")
                && !output.ends_with('\n')
            {
                output.push('\n');
            }
        } else if in_tag {
            tag.push(ch);
        } else {
            output.push(ch);
        }
    }
    if in_tag {
        return Err(ErrorKind::Malformed);
    }
    decode_xml_entities(output.trim())
}

fn decode_xml_entities(text: &str) -> Result<String, ErrorKind> {
    fn allowed(c: char) -> bool {
        matches!(c as u32, 0x9 | 0xa | 0xd | 0x20..=0xd7ff | 0xe000..=0xfffd | 0x10000..=0x10ffff)
    }
    if !text.chars().all(allowed) {
        return Err(ErrorKind::Malformed);
    }
    let mut result = String::new();
    let mut remaining = text;
    while let Some((prefix, after_ampersand)) = remaining.split_once('&') {
        result.push_str(prefix);
        let Some((entity, tail)) = after_ampersand.split_once(';') else {
            result.push('&');
            result.push_str(after_ampersand);
            return Ok(result);
        };
        let decoded = match entity {
            "lt" => Some('<'),
            "gt" => Some('>'),
            "quot" => Some('"'),
            "apos" => Some('\''),
            "amp" => Some('&'),
            _ if entity.starts_with('#') => {
                let digits = &entity[1..];
                let (digits, radix) = digits.strip_prefix('x').map_or((digits, 10), |d| (d, 16));
                let code = u32::from_str_radix(digits, radix).map_err(|_| ErrorKind::Malformed)?;
                Some(char::from_u32(code).ok_or(ErrorKind::Malformed)?)
            }
            _ => None,
        };
        if let Some(ch) = decoded {
            if !allowed(ch) {
                return Err(ErrorKind::Malformed);
            }
            result.push(ch);
        } else {
            result.push('&');
            result.push_str(entity);
            result.push(';');
        }
        remaining = tail;
    }
    result.push_str(remaining);
    Ok(result)
}

fn csv(bytes: &[u8]) -> Result<String, ErrorKind> {
    let text = std::str::from_utf8(bytes).map_err(|_| ErrorKind::Malformed)?;
    let mut rows: Vec<Vec<String>> = Vec::new();
    let mut row = Vec::new();
    let mut cell = String::new();
    let mut quoted = false;
    let mut chars = text.chars().peekable();
    while let Some(ch) = chars.next() {
        match ch {
            '"' if quoted && chars.peek() == Some(&'"') => {
                chars.next();
                cell.push('"');
            }
            '"' => quoted = !quoted,
            ',' if !quoted => {
                row.push(std::mem::take(&mut cell));
            }
            '\n' if !quoted => {
                row.push(std::mem::take(&mut cell));
                rows.push(std::mem::take(&mut row));
            }
            '\r' if !quoted && chars.peek() == Some(&'\n') => {}
            _ => cell.push(ch),
        }
    }
    if quoted {
        return Err(ErrorKind::Malformed);
    }
    if !row.is_empty() || !cell.is_empty() {
        row.push(cell);
        rows.push(row);
    }
    if rows.is_empty() {
        return Ok(String::new());
    }
    let width = rows.iter().map(Vec::len).max().unwrap_or(0);
    let mut result = String::new();
    for (i, row) in rows.iter().enumerate() {
        result.push('|');
        for col in 0..width {
            result.push(' ');
            result.push_str(
                &row.get(col)
                    .map_or("", String::as_str)
                    .replace('|', "\\|")
                    .replace('\n', "<br>"),
            );
            result.push_str(" |");
        }
        result.push('\n');
        if i == 0 {
            result.push('|');
            for _ in 0..width {
                result.push_str(" --- |");
            }
            result.push('\n');
        }
    }
    Ok(result.trim_end().to_owned())
}

fn pdf(bytes: &[u8]) -> Result<String, ErrorKind> {
    if !bytes.starts_with(b"%PDF-") {
        return Err(ErrorKind::Malformed);
    }
    if bytes.windows(8).any(|v| v == b"/Encrypt") {
        return Err(ErrorKind::Encrypted);
    }
    if bytes.windows(6).any(|window| window == b"stream") {
        return pdf_stream::extract(bytes);
    }
    pdf_stream::text(bytes)
}

#[cfg(test)]
mod xml_tests {
    use super::*;

    #[test]
    fn decodes_numeric_references_once_and_rejects_invalid_scalars() {
        assert_eq!(
            xml_text(b"<p>&#65; &#x1F680; &amp;#38; &amp;amp;</p>"),
            Ok("A 🚀 &#38; &amp;".into())
        );
        assert_eq!(xml_text(b"<p>&#xD800;</p>"), Err(ErrorKind::Malformed));
        assert_eq!(xml_text(b"<p>&#1114112;</p>"), Err(ErrorKind::Malformed));
    }

    #[test]
    fn paragraph_property_tags_do_not_insert_newlines() {
        assert_eq!(
            xml_text(b"<w:p>A<w:pPr></w:pPr>B</w:p><w:p>C</w:p>"),
            Ok("AB\nC".into())
        );
    }
}
