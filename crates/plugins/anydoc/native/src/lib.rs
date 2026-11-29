#![forbid(unsafe_code)]

mod archive;
mod deflate;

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
        Format::Rtf => rtf(input),
        Format::Pdf => pdf(input),
        Format::Doc | Format::Ppt => legacy(input),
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
            if (tag.starts_with("/w:p")
                || tag.starts_with("/text:p")
                || tag.starts_with("/p")
                || tag.starts_with("/a:p")
                || tag.starts_with("/row"))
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
    Ok(output
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&apos;", "'")
        .replace("&amp;", "&")
        .trim()
        .to_owned())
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

fn rtf(bytes: &[u8]) -> Result<String, ErrorKind> {
    if !bytes.starts_with(b"{\\rtf") {
        return Err(ErrorKind::Malformed);
    }
    let text = std::str::from_utf8(bytes).map_err(|_| ErrorKind::Malformed)?;
    let mut chars = text.chars().peekable();
    let mut out = String::new();
    while let Some(ch) = chars.next() {
        match ch {
            '{' | '}' => {}
            '\\' => {
                if matches!(chars.peek(), Some('\\' | '{' | '}')) {
                    if let Some(c) = chars.next() {
                        out.push(c);
                    }
                    continue;
                }
                let mut word = String::new();
                while chars.peek().is_some_and(|c| c.is_ascii_alphabetic()) {
                    if let Some(c) = chars.next() {
                        word.push(c);
                    }
                }
                while chars
                    .peek()
                    .is_some_and(|c| c.is_ascii_digit() || *c == '-')
                {
                    chars.next();
                }
                if chars.peek() == Some(&' ') {
                    chars.next();
                }
                if word == "par" || word == "line" {
                    out.push('\n');
                }
                if word == "tab" {
                    out.push('\t');
                }
            }
            '\r' | '\n' => {}
            _ => out.push(ch),
        }
    }
    Ok(out.trim().to_owned())
}

fn pdf(bytes: &[u8]) -> Result<String, ErrorKind> {
    if !bytes.starts_with(b"%PDF-") {
        return Err(ErrorKind::Malformed);
    }
    if bytes.windows(8).any(|v| v == b"/Encrypt") {
        return Err(ErrorKind::Encrypted);
    }
    let mut output = String::new();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'(' {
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
                    buf.push(bytes[i]);
                    i += 1;
                } else {
                    buf.push(b);
                }
            }
            if !closed {
                return Err(ErrorKind::Malformed);
            }
            if let Ok(s) = std::str::from_utf8(&buf) {
                if !output.is_empty() {
                    output.push(' ');
                }
                output.push_str(s);
            }
        } else {
            i += 1;
        }
    }
    Ok(output)
}

fn legacy(bytes: &[u8]) -> Result<String, ErrorKind> {
    if !bytes.starts_with(&[0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1]) {
        return Err(ErrorKind::Malformed);
    }
    let mut out = String::new();
    let mut run = String::new();
    for &b in &bytes[8..] {
        if b.is_ascii_graphic() || b == b' ' {
            run.push(char::from(b));
        } else {
            if run.trim().len() >= 4 {
                if !out.is_empty() {
                    out.push('\n');
                }
                out.push_str(run.trim());
            }
            run.clear();
        }
    }
    if run.trim().len() >= 4 {
        if !out.is_empty() {
            out.push('\n');
        }
        out.push_str(run.trim());
    }
    Ok(out)
}
